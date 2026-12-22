import AppKit
import AVFoundation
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
        """)
    }

    // MARK: - ctrl probe

    static func runProbe(_ args: [String]) async throws {
        let urlString = optionValue("--url", in: args) ?? Ctrl.defaultServerURL.absoluteString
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
            ?? models.first(where: { $0.id == Ctrl.defaultModelID })?.id
            ?? models.first(where: { $0.status == "loaded" })?.id
            ?? models.first?.id
            ?? Ctrl.defaultModelID

        // Load prompts/system.md if present in repo/cwd, else use a minimal probe system prompt.
        let systemPrompt = loadSystemPrompt() ?? "You are ctrl, a fast macOS desktop assistant. Be terse."
        let probeTools: [ToolDefinition] = [
            ToolDefinition(
                name: "open_app",
                description: "Launch or focus a macOS application.",
                parameters: [
                    "type": "object",
                    "properties": [
                        "app": ["type": "string", "description": "Application name or bundle id"],
                    ],
                    "required": ["app"],
                ]
            ),
        ]

        // Create a stable session prefix (~250+ tokens) so sfnx KV cache hits cleanly on turn 2.
        let sessionProfile = """
        User profile:
        - Preferred terminal: Ghostty
        - Primary repo: ~/projects/ctrl
        - Inference server: infer (192.168.1.31:8080/v1) running sfnx with qwen4-35b-a3b
        - Safety policy: Always confirm before sending emails/messages or deleting files.
        """
        let sysMsg = ChatMessage.system(systemPrompt + "\n\n" + sessionProfile)
        let opts = ChatRequestOptions(model: modelID, enableThinking: thinking, maxTokens: 64, timeoutSeconds: 20)

        print("\n=== Live Prefix KV-Cache Probe (model=\(modelID), enable_thinking=\(thinking)) ===")
        let turn1Messages: [ChatMessage] = [
            sysMsg,
            .userText("Reply with exactly the single word: READY"),
        ]
        let r1 = try await client.chat(messages: turn1Messages, tools: probeTools, options: opts)
        printTurn("Turn 1 (cold)", r1)

        let turn2Messages: [ChatMessage] = turn1Messages + [
            .assistant(content: r1.toolCalls.isEmpty ? r1.content : nil, toolCalls: r1.toolCalls),
            .userText("Open my preferred terminal."),
        ]
        let r2 = try await client.chat(messages: turn2Messages, tools: probeTools, options: opts)
        printTurn("Turn 2 (warm)", r2)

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
            fputs("ERROR: Accessibility permission not granted. Enable your terminal in System Settings > Privacy & Security > Accessibility.\n", stderr)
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

    // MARK: - Helpers

    private static func optionValue(_ flag: String, in args: [String]) -> String? {
        guard let idx = args.firstIndex(of: flag), idx + 1 < args.count else { return nil }
        return args[idx + 1]
    }

    private static func loadSystemPrompt() -> String? {
        let candidates = [
            URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("prompts/system.md"),
            URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent().appendingPathComponent("prompts/system.md"),
        ]
        for url in candidates where FileManager.default.fileExists(atPath: url.path) {
            if let text = try? String(contentsOf: url, encoding: .utf8), !text.isEmpty {
                return text
            }
        }
        return nil
    }
}
