import AppKit
import AVFoundation
import CtrlAgent
import CtrlAudio
import CtrlCore
import CtrlInference
import CtrlSystem
import Darwin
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
                try await runTrace(rest)
            case "skills":
                try runSkills(rest)
            case "eval":
                try await runEval(rest)
            case "connect":
                try await ConnectCommand.run(rest)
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
          ctrl probe [--url <base>] [--protocol openai|anthropic] [--model <id>] [--api-key <key>] [--thinking]
          ctrl ax    [--app <name>] [--limit <n>] [--json]
          ctrl snap  [--scope window|display] [--app <name>] [--max-edge <px>] [--out <file.jpg>]
          ctrl ask   [--dry-run | --live] [--persist] [--live-mic] [--url <base>] [--protocol openai|anthropic] [--model <id>] [--api-key <key>] [--no-ax] [--] "<prompt>"
          ctrl trace list [--limit <n>] | show <trace_id> | replay <trace_id> [--url <base>] [--protocol openai|anthropic] [--model <id>] [--api-key <key>]
          ctrl skills [list | show <name> | pending | approve <name> | reject <name>]
          \(ConnectCommand.usage)
          ctrl eval  [--url <base>] [--protocol openai|anthropic] [--model <id>] [--api-key <key>] [<suite.json>]

        AUTH:
          API keys are resolved in order: --api-key, CTRL_API_KEY, then ANTHROPIC_API_KEY or OPENAI_API_KEY (only for
          api.anthropic.com or api.openai.com), then the key saved in Ctrl's Settings for that server.
        """)
    }

    static func parseAPIProtocol(_ raw: String?) throws -> APIProtocol? {
        guard let raw else { return nil }
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "openai", "openai_compatible", "openai-compatible":
            return .openAICompatible
        case "anthropic", "claude":
            return .anthropic
        default:
            throw InferenceError.invalidURL("unknown --protocol '\(raw)' (expected 'openai' or 'anthropic')")
        }
    }

    static func applyServerOptions(_ parsed: ParsedCLIArgs, to config: inout HostSettings) throws {
        try config.apply(
            url: parsed.option("--url"),
            apiProtocol: parseAPIProtocol(parsed.option("--protocol")),
            model: parsed.option("--model")
        )
    }

    static func resolveCLIAPIKey(flagValue: String?, server: URL) -> (key: String?, source: String) {
        if let key = APIEndpointAuth.normalizedAPIKey(flagValue) {
            return (key, "--api-key")
        }
        let env = ProcessInfo.processInfo.environment
        if let key = APIEndpointAuth.normalizedAPIKey(env["CTRL_API_KEY"]) {
            return (key, "CTRL_API_KEY")
        }
        let providerEnvVars = ["anthropic": "ANTHROPIC_API_KEY", "openai": "OPENAI_API_KEY"]
        if let name = APIProviderPreset.matching(server).flatMap({ providerEnvVars[$0.id] }),
           let key = APIEndpointAuth.normalizedAPIKey(env[name]) {
            return (key, name)
        }
        do {
            if let key = try KeychainSecretStore().read(.inferenceAPIKey, for: server) {
                return (key, "Keychain")
            }
        } catch {
            fputs("WARNING: Could not read API key from Keychain: \(error)\n", stderr)
        }
        return (nil, "none")
    }

    static func makeInferenceClient(
        config: HostSettings,
        baseURL: URL? = nil,
        apiKey: String?
    ) -> any InferenceClient & InferenceBackend {
        let url = baseURL ?? config.serverBaseURL
        switch config.apiProtocol {
        case .openAICompatible:
            return OpenAIClient(
                baseURL: url,
                apiKey: apiKey,
                thinkingParameterStyle: config.thinkingParameterStyle
            )
        case .anthropic:
            return AnthropicClient(baseURL: url, apiKey: apiKey)
        }
    }

    // MARK: - ctrl probe

    static func runProbe(_ args: [String]) async throws {
        let parsed = try ParsedCLIArgs.parse(args, booleanFlags: ["--thinking"], valueFlags: ["--url", "--protocol", "--model", "--api-key"])
        var config = HostSettingsStore().load()
        try applyServerOptions(parsed, to: &config)
        let baseURL = config.serverBaseURL
        let requestedModel = parsed.option("--model")
        let thinking = parsed.hasFlag("--thinking")
        let auth = resolveCLIAPIKey(flagValue: parsed.option("--api-key"), server: config.serverBaseURL)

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

        print("\n=== Inference Server (\(baseURL.absoluteString) | protocol=\(config.apiProtocol.rawValue) | auth=\(auth.source)) ===")
        let client = makeInferenceClient(config: config, baseURL: baseURL, apiKey: auth.key)
        let models = try await client.listModels()
        for m in models {
            let ctx = m.nCtx.map { "\($0)" } ?? "?"
            let status = m.status ?? "?"
            let mods = m.inputModalities.joined(separator: ",")
            print("  • \(m.id) [status=\(status), n_ctx=\(ctx), in=[\(mods)]]")
        }

        let configuredModel = config.modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        let modelID = requestedModel
            ?? (!configuredModel.isEmpty ? models.first(where: { $0.id == configuredModel })?.id : nil)
            ?? models.first(where: { $0.status == "loaded" })?.id
            ?? models.first?.id
            ?? configuredModel
        guard !modelID.isEmpty else {
            throw InferenceError.missingModel
        }

        let systemPrompt = try PromptLoader.load("system.md")
        let probeTools = ToolRegistry.tier1Tools
        let storedProfile = (try? CtrlStore().loadProfile())?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let sessionProfile = storedProfile.isEmpty ? """
        User profile:
        - Inference endpoint: \(baseURL.absoluteString)
        - Model: \(modelID)
        """ : storedProfile
        let thread = ThreadSession(
            systemPrompt: systemPrompt,
            profileText: sessionProfile,
            ttsEnabled: config.ttsEnabled
        )
        let opts = ChatRequestOptions(model: modelID, enableThinking: thinking, maxTokens: 64)

        print("\n=== Live Prefix KV-Cache Probe (model=\(modelID), enable_thinking=\(thinking)) ===")
        let turn1Messages: [ChatMessage] = [thread.systemMessage, .userText(thread.silenceRequest)]
        let r1 = try await client.chat(messages: turn1Messages, tools: probeTools, options: opts)
        printTurn("Turn 1 (cold root)", r1)

        let turn2Messages: [ChatMessage] = turn1Messages + [
            .assistant(content: r1.toolCalls.isEmpty ? r1.content : nil, toolCalls: r1.toolCalls, thinkingBlocks: r1.thinkingBlocks),
            .userText("Open my preferred terminal."),
        ]
        let r2 = try await client.chat(messages: turn2Messages, tools: probeTools, options: opts)
        printTurn("Turn 2 (warm ext) ", r2)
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
        let parsed = try ParsedCLIArgs.parse(args, booleanFlags: ["--json"], valueFlags: ["--app", "--limit"])
        guard AXPermission.trusted else {
            fputs("ERROR: Accessibility permission not granted. Enable your terminal or Ctrl.app in System Settings > Privacy & Security > Accessibility.\n", stderr)
            exit(1)
        }
        let appName = parsed.option("--app")
        let limit = ParsedCLIArgs.clampedLimit(parsed.option("--limit"), default: ElementOrdering.defaultLimit, min: 1, max: 150)
        let asJSON = parsed.hasFlag("--json")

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
                appName: snap.appName, bundleID: snap.bundleID, pid: snap.pid,
                hash: snap.hash, truncated: snap.truncated, captureMs: snap.captureMs, elements: snap.elements
            )
            let enc = JSONEncoder()
            enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            let data = try enc.encode(payload)
            print(String(decoding: data, as: UTF8.self))
        } else {
            print(ElementOrdering.formatPromptTable(
                tableID: "e1", appName: snap.appName, bundleID: snap.bundleID,
                elements: snap.elements, truncated: snap.truncated
            ))
            print("\n[hash=\(snap.hash) pid=\(snap.pid) capture=\(snap.captureMs)ms]")
        }
    }

    // MARK: - ctrl snap

    static func runSnap(_ args: [String]) async throws {
        let parsed = try ParsedCLIArgs.parse(args, booleanFlags: [], valueFlags: ["--scope", "--app", "--max-edge", "--out"])
        let scopeName = parsed.option("--scope") ?? "window"
        let appName = parsed.option("--app")
        let maxEdge = ParsedCLIArgs.clampedLimit(parsed.option("--max-edge"), default: 1280, min: 128, max: 4096)
        let outPath = parsed.option("--out")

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
        let parsed = try ParsedCLIArgs.parse(
            args,
            booleanFlags: ["--dry-run", "--live", "--persist", "--no-ax", "--live-mic"],
            valueFlags: ["--url", "--protocol", "--model", "--api-key"]
        )
        var config = HostSettingsStore().load()
        try applyServerOptions(parsed, to: &config)
        guard !config.modelID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw InferenceError.missingModel
        }
        let auth = resolveCLIAPIKey(flagValue: parsed.option("--api-key"), server: config.serverBaseURL)
        let live = parsed.hasFlag("--live") && !parsed.hasFlag("--dry-run")
        let dryRun = !live
        let persist = live || parsed.hasFlag("--persist")
        let captureAX = !parsed.hasFlag("--no-ax")
        let inputSource: TurnInputSource = parsed.hasFlag("--live-mic") ? .liveVoice : .commandBar

        let userText = parsed.positionals.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !userText.isEmpty else {
            fputs("ERROR: ctrl ask requires a prompt string.\n", stderr)
            exit(2)
        }

        let systemPrompt = try PromptLoader.load("system.md")
        // The conversation in the database is ctrl's own, so this gets one for itself. Only its trace is kept, with
        // --live or --persist.
        let store = try CtrlStore(path: ":memory:")
        let ctrlStore = persist ? try CtrlStore() : nil
        if let ctrlStore {
            try store.saveProfile(ctrlStore.loadProfile())
            for rule in try ctrlStore.listAppRules() {
                _ = try store.addAppRule(bundleID: rule.bundleID, ruleText: rule.ruleText)
            }
        }
        let client = makeInferenceClient(config: config, apiKey: auth.key)
        let env = LiveDesktopEnvironment(dryRun: dryRun)
        let skillStore = SkillStore()
        // Finding #9: Leave `watch` out of one-shot `ctrl ask --live` since the CLI exits after one turn
        // with no background event loop; keep it in `--dry-run` so developers can still smoke-test prompts.
        let cliTools = live ? ToolRegistry.tier1Tools.filter { $0.name != "watch" && $0.name != "background" } : ToolRegistry.tier1Tools
        let coordinator = try TurnCoordinator(
            inference: client,
            environment: env,
            store: store,
            skillStore: skillStore,
            config: config,
            systemPrompt: systemPrompt,
            inventory: SystemInventory.capture(),
            tools: cliTools
        )

        // Wire Esc Esc killswitch in live mode (listen-only tap when Accessibility/Input Monitoring granted).
        let inputTap = UserInputTap()
        if live {
            inputTap.onKillSwitch = {
                Task { await coordinator.cancelCurrentTurn(reason: "Esc Esc kill switch") }
            }
            _ = inputTap.start()
        }
        defer { inputTap.stop() }

        let result = await coordinator.runTurn(
            userText: userText,
            captureAX: captureAX,
            inputSource: inputSource,
            onEvent: { event in
                switch event {
                case .toolStarted(let name, let rawArgs):
                    fputs("  → \(name)(\(rawArgs))\n", stderr)
                case .toolFinished(let name, let ok, let detail):
                    fputs("    [\(ok ? "OK" : "ERR")] \(name): \(detail)\n", stderr)
                case .reasoning(let s):
                    fputs("  ✦ \(s)\n", stderr)
                default:
                    break
                }
            }
        )

        if let ctrlStore, let trace = try store.loadTrace(id: result.traceID) { try ctrlStore.recordTrace(trace) }
        if !result.speakText.isEmpty {
            print("[SPEAK] \(result.speakText)")
        }
        if !result.printText.isEmpty {
            print("[PRINT]\n\(result.printText)")
        }
        let ttftStr = result.firstTTFTMs.map { String(format: "%.1fms", $0) } ?? "n/a"
        let hitPct = result.promptTokens > 0 ? String(format: "%.1f%%", Double(result.cachedTokens) / Double(result.promptTokens) * 100) : "0.0%"
        fputs("\n[trace=\(result.traceID) mode=\(dryRun ? "dry-run" : "live") input=\(inputSource.rawValue) status=\(result.status.rawValue) steps=\(result.steps) tools=\(result.toolInvocations.count) ttft=\(ttftStr) total=\(result.totalMs)ms cached=\(result.cachedTokens)/\(result.promptTokens) (\(hitPct))]\n", stderr)
        if let err = result.error {
            fputs("ERROR: \(err)\n", stderr)
            exit(1)
        }
    }

    // MARK: - ctrl trace

    static func runTrace(_ args: [String]) async throws {
        let store = try CtrlStore()
        let sub = args.first ?? "list"
        let subRest = Array(args.dropFirst())

        switch sub {
        case "list":
            let parsed = try ParsedCLIArgs.parse(subRest, booleanFlags: [], valueFlags: ["--limit"])
            let limit = ParsedCLIArgs.clampedLimit(parsed.option("--limit"), default: 20, min: 1, max: 500)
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
            guard let id = subRest.first else {
                fputs("USAGE: ctrl trace show <trace_id>\n", stderr)
                exit(2)
            }
            guard let t = try store.loadTrace(id: id) else {
                fputs("Trace '\(id)' not found.\n", stderr)
                exit(1)
            }
            let enc = JSONEncoder()
            enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            let data = try enc.encode(t)
            print(String(decoding: data, as: UTF8.self))

        case "replay":
            // Options may come before or after the trace ID.
            let idFirst = subRest.first.map { !$0.hasPrefix("-") } ?? false
            let parsed = try ParsedCLIArgs.parse(
                idFirst ? Array(subRest.dropFirst()) : Array(subRest),
                booleanFlags: [], valueFlags: ["--url", "--protocol", "--model", "--api-key"]
            )
            let positionals = (idFirst ? [subRest[subRest.startIndex]] : []) + parsed.positionals
            if positionals.count > 1 { throw CLIParseError.unexpectedArgument(positionals[1]) }
            guard let id = positionals.first else {
                fputs("USAGE: ctrl trace replay <trace_id> [--url <base>] [--protocol openai|anthropic] [--model <id>] [--api-key <key>]\n", stderr)
                exit(2)
            }
            guard let orig = try store.loadTrace(id: id) else {
                fputs("Trace '\(id)' not found.\n", stderr)
                exit(1)
            }
            var config = HostSettingsStore().load()
            try applyServerOptions(parsed, to: &config)
            guard !config.modelID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw InferenceError.missingModel
            }
            let auth = resolveCLIAPIKey(flagValue: parsed.option("--api-key"), server: config.serverBaseURL)

            let systemPrompt = try PromptLoader.load("system.md")
            let client = makeInferenceClient(config: config, apiKey: auth.key)
            let env = LiveDesktopEnvironment(dryRun: true)
            let replayStore = try CtrlStore(path: ":memory:")
            let coord = try TurnCoordinator(
                inference: client, environment: env, store: replayStore,
                config: config, systemPrompt: systemPrompt, inventory: SystemInventory.capture()
            )
            print("=== Replaying Trace \(orig.id) (dry-run) ===")
            print("  Prompt:   \"\(orig.userText)\"")
            print("  Original: status=\(orig.status) tools=\(orig.toolCallsCount) ttft=\(orig.ttftMs.map { String(format: "%.1fms", $0) } ?? "n/a") total=\(String(format: "%.1fms", orig.totalMs))")
            let res = await coord.runTurn(userText: orig.userText, captureAX: false)
            print("  Replay:   status=\(res.status.rawValue) tools=\(res.toolInvocations.count) ttft=\(res.firstTTFTMs.map { String(format: "%.1fms", $0) } ?? "n/a") total=\(String(format: "%.1fms", res.totalMs))")
            for inv in res.toolInvocations {
                print("    → \(inv.name)(\(inv.rawArguments)) [\(inv.ok ? "OK" : "ERR")] \(inv.detail)")
            }

        default:
            fputs("USAGE: ctrl trace list [--limit <n>] | show <trace_id> | replay <trace_id>\n", stderr)
            exit(2)
        }
    }

    // MARK: - ctrl skills

    static func runSkills(_ args: [String]) throws {
        let skillStore = SkillStore()
        let sub = args.first ?? "list"
        let subRest = Array(args.dropFirst())

        switch sub {
        case "list":
            let scan = skillStore.listIndex()
            if scan.skills.isEmpty {
                print("No skills found in \(skillStore.rootDirectory.path).")
            } else {
                for s in scan.skills {
                    let bundles = s.bundleIDs.isEmpty ? "" : " [\(s.bundleIDs.joined(separator: ", "))]"
                    print("\(s.name)  (\(s.category.rawValue))\(bundles)  — \(s.description)")
                }
            }
            let pending = skillStore.listPendingSkills()
            if !pending.isEmpty {
                print("\nPending approval:")
                for p in pending {
                    print("  \(p.document.metadata.name)  (\(p.document.metadata.category.rawValue))  — \(p.document.metadata.description)")
                }
            }
            for d in scan.diagnostics {
                fputs("WARNING: \(d)\n", stderr)
            }

        case "pending":
            let pending = skillStore.listPendingSkills()
            if pending.isEmpty {
                print("No pending skill drafts.")
            } else {
                for p in pending {
                    print("== \(p.document.metadata.name) (\(p.reason)) ==")
                    print(SkillStore.serialize(metadata: p.document.metadata, body: p.document.body))
                }
            }

        case "approve":
            guard let name = subRest.first else {
                fputs("USAGE: ctrl skills approve <name>\n", stderr)
                exit(2)
            }
            let cfg = HostSettingsStore().load()
            let saved = try skillStore.approvePendingSkill(name: name, excludedBundleIDs: cfg.excludedBundleIDs)
            print("Approved skill '\(saved.metadata.name)' -> \(saved.metadata.filePath)")

        case "reject":
            guard let name = subRest.first else {
                fputs("USAGE: ctrl skills reject <name>\n", stderr)
                exit(2)
            }
            try skillStore.rejectPendingSkill(name: name)
            print("Discarded pending skill '\(name)'")

        case "show":
            guard let name = subRest.first else {
                fputs("USAGE: ctrl skills show <name>\n", stderr)
                exit(2)
            }
            let doc = try skillStore.readSkill(name: name)
            print(SkillStore.serialize(metadata: doc.metadata, body: doc.body))

        default:
            fputs("USAGE: ctrl skills [list | show <name> | pending | approve <name> | reject <name>]\n", stderr)
            exit(2)
        }
    }

    // MARK: - ctrl eval

    static func runEval(_ args: [String]) async throws {
        let parsed = try ParsedCLIArgs.parse(args, booleanFlags: [], valueFlags: ["--url", "--protocol", "--model", "--api-key"])
        var config = HostSettingsStore().load()
        try applyServerOptions(parsed, to: &config)
        guard !config.modelID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw InferenceError.missingModel
        }
        let auth = resolveCLIAPIKey(flagValue: parsed.option("--api-key"), server: config.serverBaseURL)
        let systemPrompt = try PromptLoader.load("system.md")
        let client = makeInferenceClient(config: config, apiKey: auth.key)

        let results: [EvalCaseResult]
        if let suitePath = parsed.positionals.first {
            let url = URL(fileURLWithPath: (suitePath as NSString).expandingTildeInPath)
            print("=== External Eval Suite (\(url.lastPathComponent) | \(config.modelID) @ \(config.serverBaseURL.absoluteString)) ===")
            results = try await Phase1EvalSuite.runJSONSuite(at: url, inference: client, config: config, systemPrompt: systemPrompt)
        } else {
            print("=== Phase 1 Smoke Eval Suite (\(config.modelID) @ \(config.serverBaseURL.absoluteString)) ===")
            results = try await Phase1EvalSuite.run(inference: client, config: config, systemPrompt: systemPrompt)
        }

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
}
