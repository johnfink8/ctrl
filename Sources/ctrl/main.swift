import AppKit
import AVFoundation
import CtrlAgent
import CtrlCore
import CtrlInference
import CtrlSystem
import Foundation

@main
struct CtrlCLI {
    static func main() async {
        let args = Array(CommandLine.arguments.dropFirst())
        guard let cmd = args.first else {
            printUsage()
            exit(0)
        }
        let rest = Array(args.dropFirst())

        do {
            switch cmd {
            case "probe":
                try await runProbe(rest)
            case "ax":
                try runAX(rest)
            case "snap":
                try await runSnap(rest)
            case "ask":
                try await runAsk(rest)
            case "trace":
                try runTrace(rest)
            case "eval":
                try await runEval(rest)
            case "-h", "--help", "help":
                printUsage()
            default:
                fputs("Unknown subcommand: \(cmd)\n", stderr)
                printUsage()
                exit(2)
            }
        } catch {
            fputs("ERROR: \(error)\n", stderr)
            exit(1)
        }
    }

    static func printUsage() {
        print("""
        ctrl — native macOS voice-and-screen assistant CLI

        USAGE:
          ctrl probe [--url <base>] [--model <id>] [--thinking]
          ctrl ax    [--app <name>] [--limit <n>] [--json]
          ctrl snap  [--scope window|display] [--app <name>] [--max-edge <px>] [--out <file.jpg>]
          ctrl ask   [--dry-run | --live] [--url <base>] [--model <id>] [--no-ax] "<prompt>"
          ctrl trace list [--limit <n>] | show <trace_id>
          ctrl eval  [--url <base>] [--model <id>]
        """)
    }

    // MARK: - ctrl probe

    static func runProbe(_ args: [String]) async throws {
        let config = CtrlConfigStore().load()
        let urlString = optionValue("--url", in: args) ?? config.serverBaseURL.absoluteString
        guard let baseURL = URL(string: urlString) else {
            throw InferenceError.invalidURL(urlString)
        }
        let requestedModel = optionValue("--model", in: args)
        let thinking = args.contains("--thinking")

        print("=== macOS Permissions ===")
        print("  Accessibility:    \(AXPermission.trusted ? "GRANTED" : "MISSING")")
        print("  Screen Recording: \(ScreenCapturer.hasPermission ? "GRANTED" : "MISSING")")
        let micStatus: String
        switch MicStreamer.permission {
        case .authorized: micStatus = "GRANTED"
        case .notDetermined: micStatus = "NOT_DETERMINED"
        case .denied: micStatus = "DENIED"
        case .restricted: micStatus = "RESTRICTED"
        @unknown default: micStatus = "UNKNOWN"
        }
        print("  Microphone:       \(micStatus)")
        print("  Displays:         \(Displays.all().map { "\($0.id) (\(Int($0.widthPt))x\(Int($0.heightPt))pt @\($0.scale)x)" }.joined(separator: ", "))")

        print("\n=== Inference Server (\(baseURL.absoluteString)) ===")
        let client = SfnxClient(baseURL: baseURL)
        let models = try await client.listModels()
        for m in models {
            let ctx = m.nCtx.map { "\($0)" } ?? "?"
            let status = m.status ?? "?"
            let mods = m.inputModalities.joined(separator: ",")
            print("  • \(m.id) [status=\(status), n_ctx=\(ctx), in=[\(mods)]]")
        }

        let modelID = requestedModel
            ?? models.first(where: { $0.id == config.modelID })?.id
            ?? models.first(where: { $0.status == "loaded" })?.id
            ?? models.first?.id
            ?? config.modelID

        let systemPrompt = try PromptLoader.load("system.md")
        let probeTools = ToolRegistry.tier1Tools

        let sessionProfile = """
        User profile:
        - Preferred terminal: Ghostty
        - Primary repo: ~/projects/ctrl
        - Inference server: infer (192.168.1.31:8080/v1) running sfnx with qwen4-35b-a3b
        """
        let sysMsg = ChatMessage.system(systemPrompt + "\n\n" + sessionProfile)
        let opts = ChatRequestOptions(model: modelID, enableThinking: thinking, maxTokens: 64, temperature: 0.0, timeoutSeconds: 20)

        print("\n=== Live Prefix KV-Cache Probe (model=\(modelID), enable_thinking=\(thinking)) ===")
        let turn1Messages: [ChatMessage] = [
            sysMsg,
            .userText(ThreadSession.warmupPrompt),
        ]
        let r1 = try await client.chat(messages: turn1Messages, tools: probeTools, options: opts)
        printTurn("Turn 1 (cold root)", r1)

        let turn2Messages: [ChatMessage] = turn1Messages + [
            .assistant(content: r1.toolCalls.isEmpty ? r1.content : nil, toolCalls: r1.toolCalls),
            .userText("Open my preferred terminal."),
        ]
        let r2 = try await client.chat(messages: turn2Messages, tools: probeTools, options: opts)
        printTurn("Turn 2 (warm ext) ", r2)

        CtrlLogger.shared.info(
            "probe",
            "model=\(modelID) t1_ttft=\(r1.ttftMs ?? -1)ms t2_ttft=\(r2.ttftMs ?? -1)ms t2_cached=\(r2.usage.cachedTokens)/\(r2.usage.promptTokens)"
        )
    }

    private static func printTurn(_ label: String, _ r: ChatResponse) {
        let ttft = r.ttftMs.map { String(format: "%.1f ms", $0) } ?? "n/a"
        let total = String(format: "%.1f ms", r.totalMs)
        let hitPct = String(format: "%.1f%%", r.usage.cacheHitRatio * 100)
        let toolsDesc = r.toolCalls.map { "\($0.name)(\($0.rawArguments))" }.joined(separator: ", ")
        let outDesc = toolsDesc.isEmpty ? "text=\"\(r.content.trimmingCharacters(in: .whitespacesAndNewlines))\"" : "tools=[\(toolsDesc)]"
        print("  \(label): TTFT=\(ttft) | total=\(total) | prompt=\(r.usage.promptTokens) cached=\(r.usage.cachedTokens) (\(hitPct)) | reasoning=\(r.reasoning.count)ch | \(outDesc)")
    }

    // MARK: - ctrl ax

    static func runAX(_ args: [String]) throws {
        guard AXPermission.trusted else {
            fputs("ERROR: Accessibility permission not granted. Enable your terminal or Ctrl.app in System Settings > Privacy & Security > Accessibility.\n", stderr)
            exit(1)
        }
        let appName = optionValue("--app", in: args)
        let limit = optionValue("--limit", in: args).flatMap(Int.init) ?? ElementOrdering.defaultLimit
        let asJSON = args.contains("--json")

        let targetApp: NSRunningApplication?
        if let appName {
            guard let found = Apps.find(appName) else {
                fputs("ERROR: Running app '\(appName)' not found.\n", stderr)
                exit(1)
            }
            targetApp = found
        } else {
            targetApp = nil
        }

        guard let snap = AXSearch.captureTable(of: targetApp, limit: limit) else {
            fputs("ERROR: Could not capture AX table (no frontmost non-self application).\n", stderr)
            exit(1)
        }

        if asJSON {
            struct AXJSONOut: Encodable {
                let appName: String
                let bundleID: String?
                let pid: pid_t
                let hash: String
                let truncated: Bool
                let captureMs: Double
                let elements: [AXElementInfo]
            }
            let payload = AXJSONOut(
                appName: snap.appName,
                bundleID: snap.bundleID,
                pid: snap.pid,
                hash: snap.hash,
                truncated: snap.truncated,
                captureMs: snap.captureMs,
                elements: snap.elements
            )
            let enc = JSONEncoder()
            enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            let data = try enc.encode(payload)
            print(String(decoding: data, as: UTF8.self))
        } else {
            print(ElementOrdering.formatPromptTable(
                tableID: "e1",
                appName: snap.appName,
                bundleID: snap.bundleID,
                elements: snap.elements,
                truncated: snap.truncated
            ))
            print("\n[hash=\(snap.hash) pid=\(snap.pid) capture=\(snap.captureMs)ms]")
        }
    }

    // MARK: - ctrl snap

    static func runSnap(_ args: [String]) async throws {
        let scopeName = optionValue("--scope", in: args) ?? "window"
        let appName = optionValue("--app", in: args)
        let maxEdge = optionValue("--max-edge", in: args).flatMap(Int.init) ?? 1280
        let outPath = optionValue("--out", in: args)

        let scope: CaptureScope
        if let appName {
            guard let found = Apps.find(appName) else {
                fputs("ERROR: Running app '\(appName)' not found.\n", stderr)
                exit(1)
            }
            scope = .appWindow(pid: found.processIdentifier)
        } else if scopeName == "display" {
            scope = .display(nil)
        } else {
            scope = .frontmostWindow
        }

        let capturer = ScreenCapturer()
        let result = try await capturer.capture(scope: scope, maxEdge: maxEdge)

        print("Captured \(result.width)x\(result.height) JPEG (\(result.jpeg.count) bytes) in \(result.captureMs) ms")
        print("  region:   \(Int(result.region.x)),\(Int(result.region.y)) \(Int(result.region.widthPt))x\(Int(result.region.heightPt))pt (scale=\(result.region.scale)x, cropped=\(result.cropped))")
        print("  hash:     \(result.frameHash)")
        print("  redacted: \(result.redactedFieldCount) secure field(s)")

        if let outPath {
            let url = URL(fileURLWithPath: (outPath as NSString).expandingTildeInPath)
            try result.jpeg.write(to: url)
            print("  saved:    \(url.path)")
        }
    }

    // MARK: - ctrl ask

    static func runAsk(_ args: [String]) async throws {
        var config = CtrlConfigStore().load()
        if let rawURL = optionValue("--url", in: args) {
            guard let u = URL(string: rawURL) else { throw InferenceError.invalidURL(rawURL) }
            config.serverBaseURL = u
        }
        if let model = optionValue("--model", in: args) {
            config.modelID = model
        }
        let live = args.contains("--live")
        let dryRun = !live
        let captureAX = !args.contains("--no-ax")

        let promptWords = positionalArgs(in: args, valueFlags: ["--url", "--model"])
        let userText = promptWords.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !userText.isEmpty else {
            fputs("ERROR: ctrl ask requires a prompt string.\n", stderr)
            exit(2)
        }

        let systemPrompt = try PromptLoader.load("system.md")
        let store = try CtrlStore()
        let client = SfnxClient(baseURL: config.serverBaseURL)
        let env = LiveDesktopEnvironment(dryRun: dryRun)
        let coordinator = try TurnCoordinator(
            inference: client,
            environment: env,
            store: store,
            config: config,
            systemPrompt: systemPrompt,
            inventory: SystemInventory.capture()
        )

        let result = await coordinator.runTurn(
            userText: userText,
            captureAX: captureAX,
            confirmationHandler: { summary, risk, source in
                if dryRun {
                    return .deferred
                }
                fputs("\n[CONFIRMATION REQUIRED (\(source) / \(risk.rawValue))]: \(summary)\nAllow? [y/N]: ", stderr)
                if let line = readLine()?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                   line == "y" || line == "yes" {
                    return .approved
                }
                return .denied(reason: "User declined in CLI")
            },
            onEvent: { event in
                switch event {
                case .toolStarted(let name, let rawArgs):
                    fputs("  → \(name)(\(rawArgs))\n", stderr)
                case .toolFinished(let name, let ok, let detail):
                    fputs("    [\(ok ? "OK" : "ERR")] \(name): \(detail)\n", stderr)
                case .confirmationRequired(let summary, let risk, let source):
                    fputs("  ! [GATE \(source)/\(risk.rawValue)] \(summary)\n", stderr)
                default:
                    break
                }
            }
        )

        if !result.answerText.isEmpty {
            print(result.answerText)
        }
        let ttftStr = result.firstTTFTMs.map { String(format: "%.1fms", $0) } ?? "n/a"
        let hitPct = result.promptTokens > 0 ? String(format: "%.1f%%", Double(result.cachedTokens) / Double(result.promptTokens) * 100) : "0.0%"
        fputs("\n[trace=\(result.traceID) mode=\(dryRun ? "dry-run" : "live") status=\(result.status.rawValue) steps=\(result.steps) tools=\(result.toolInvocations.count) ttft=\(ttftStr) total=\(result.totalMs)ms cached=\(result.cachedTokens)/\(result.promptTokens) (\(hitPct))]\n", stderr)
        if let err = result.error {
            fputs("ERROR: \(err)\n", stderr)
            exit(1)
        }
    }

    // MARK: - ctrl trace

    static func runTrace(_ args: [String]) throws {
        let store = try CtrlStore()
        let sub = args.first ?? "list"
        switch sub {
        case "list":
            let limit = optionValue("--limit", in: args).flatMap(Int.init) ?? 20
            let traces = try store.listTraces(limit: limit)
            if traces.isEmpty {
                print("No traces recorded yet.")
                return
            }
            for t in traces {
                let ttft = t.ttftMs.map { String(format: "%.0fms", $0) } ?? "-"
                print("\(t.id)  [\(t.status)]  ttft=\(ttft)  total=\(String(format: "%.0fms", t.totalMs))  tools=\(t.toolCallsCount)  cached=\(t.cachedTokens)/\(t.promptTokens)  \"\(t.userText.prefix(60))\"")
            }
        case "show":
            guard args.count >= 2 else {
                fputs("USAGE: ctrl trace show <trace_id>\n", stderr)
                exit(2)
            }
            guard let t = try store.loadTrace(id: args[1]) else {
                fputs("Trace '\(args[1])' not found.\n", stderr)
                exit(1)
            }
            let enc = JSONEncoder()
            enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            let data = try enc.encode(t)
            print(String(decoding: data, as: UTF8.self))
        default:
            fputs("USAGE: ctrl trace list [--limit <n>] | show <trace_id>\n", stderr)
            exit(2)
        }
    }

    // MARK: - ctrl eval

    static func runEval(_ args: [String]) async throws {
        var config = CtrlConfigStore().load()
        if let rawURL = optionValue("--url", in: args) {
            guard let u = URL(string: rawURL) else { throw InferenceError.invalidURL(rawURL) }
            config.serverBaseURL = u
        }
        if let model = optionValue("--model", in: args) {
            config.modelID = model
        }
        let systemPrompt = try PromptLoader.load("system.md")
        let client = SfnxClient(baseURL: config.serverBaseURL)

        print("=== Phase 1 Smoke Eval Suite (\(config.modelID) @ \(config.serverBaseURL.absoluteString)) ===")
        let results = try await Phase1EvalSuite.run(inference: client, config: config, systemPrompt: systemPrompt)
        var passed = 0
        for r in results {
            if r.passed { passed += 1 }
            let ttft = r.ttftMs.map { String(format: "%6.1fms", $0) } ?? "     n/a"
            let tot = String(format: "%6.1fms", r.totalMs)
            let pct = r.promptTokens > 0 ? String(format: "%5.1f%%", Double(r.cachedTokens) / Double(r.promptTokens) * 100) : "  0.0%"
            print("  [\(r.passed ? "PASS" : "FAIL")] \(r.id.padding(toLength: 26, withPad: " ", startingAt: 0)) TTFT=\(ttft) total=\(tot) cache=\(pct) | \(r.detail)")
        }
        print("\nOverall: \(passed)/\(results.count) passed")
        if passed < results.count {
            exit(1)
        }
    }

    // MARK: - CLI Arg Helpers

    private static func optionValue(_ flag: String, in args: [String]) -> String? {
        guard let idx = args.firstIndex(of: flag), idx + 1 < args.count else { return nil }
        return args[idx + 1]
    }

    private static func positionalArgs(in args: [String], valueFlags: Set<String>) -> [String] {
        var out: [String] = []
        var i = 0
        while i < args.count {
            let a = args[i]
            if valueFlags.contains(a) {
                i += 2
                continue
            }
            if a.hasPrefix("--") {
                i += 1
                continue
            }
            out.append(a)
            i += 1
        }
        return out
    }
}
