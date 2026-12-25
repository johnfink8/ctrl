import CtrlCore
import Foundation
import Synchronization

/// Pure-Swift native Anthropic Messages API (`2023-06-01`) HTTP/2 + SSE client.
///
/// Supports:
/// - `x-api-key` + `anthropic-version: 2023-06-01` authentication & `/v1/models` discovery
/// - Streaming SSE (`message_start`, `content_block_start/delta/stop`, `message_delta`, `message_stop`)
/// - Ephemeral prompt caching (`cache_control: {"type": "ephemeral"}`) on system prompt, last tool, and
///   conversation prefix, reporting `cache_read_input_tokens` in `TokenUsage.cachedTokens`
/// - Native multimodal JPEG `image` content blocks and Anthropic `tool_use` / `tool_result` blocks
/// - Strict user/assistant role alternation by coalescing consecutive same-role messages
/// - Thinking in the form each model accepts, with signed `ThinkingBlock`s sent back across multi-turn tool calls
/// - Normalized `finishReason` (`end_turn`/`stop_sequence` → `stop`, `tool_use` → `tool_calls`,
///   `max_tokens`/`model_context_window_exceeded` → `length`), with `refusal` thrown as `InferenceError.refused`
public final class AnthropicClient: InferenceClient, @unchecked Sendable {
    public static let defaultBaseURL = URL(string: "https://api.anthropic.com/v1")!
    public static let apiVersion = "2023-06-01"
    public static let minThinkingBudgetTokens = 1024
    /// Thinking counts toward `max_tokens`, so a smaller limit can end a reply before its first word.
    public static let thinkingMaxTokensFloor = 16_000
    /// What to allow when the server doesn't say how much a model can write. Every current Claude model takes it.
    static let unknownMaxOutput = 32_000

    public let baseURL: URL
    public let apiKey: String?
    public let session: URLSession
    private let maxOutputs = Mutex<[String: Int]>([:])

    public init(
        baseURL: URL = AnthropicClient.defaultBaseURL,
        apiKey: String? = nil,
        sessionConfiguration: URLSessionConfiguration? = nil
    ) {
        self.baseURL = baseURL
        self.apiKey = APIEndpointAuth.normalizedAPIKey(apiKey)
        let cfg = sessionConfiguration ?? OpenAIClient.makeSessionConfiguration(for: baseURL)
        self.session = URLSession(configuration: cfg)
    }

    // MARK: - Model Discovery

    public func listModels(timeoutSeconds: TimeInterval = 10) async throws -> [ModelInfo] {
        // Without a limit, the API lists only the 20 newest models.
        let url = endpoint("models").appending(queryItems: [URLQueryItem(name: "limit", value: "1000")])
        var req = URLRequest(url: url, timeoutInterval: timeoutSeconds)
        req.httpMethod = "GET"
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        applyAnthropicHeaders(to: &req)

        let probeCfg = (session.configuration.copy() as? URLSessionConfiguration)
            ?? OpenAIClient.makeSessionConfiguration(for: baseURL)
        // macOS may first have to ask the user whether this app can reach the local network.
        probeCfg.waitsForConnectivity = true
        probeCfg.timeoutIntervalForResource = max(1, timeoutSeconds)
        let probeSession = URLSession(configuration: probeCfg)
        defer { probeSession.finishTasksAndInvalidate() }

        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await probeSession.data(for: req)
        } catch {
            throw InferenceError.transport(error.localizedDescription)
        }
        try validateHTTP(response, body: data)

        struct ModelsEnvelope: Decodable {
            let data: [ModelInfo]
        }
        do {
            return try JSONDecoder().decode(ModelsEnvelope.self, from: data).data
        } catch {
            let preview = String(decoding: data.prefix(240), as: UTF8.self)
            throw InferenceError.invalidResponse("failed to decode Anthropic /models: \(error) — body: \(preview)")
        }
    }

    /// Claude's API insists on a limit for each reply, so this is the most the model can write.
    private func maxOutput(of model: String) async throws -> Int {
        if let known = maxOutputs.withLock({ $0[model] }) { return known }
        var req = URLRequest(url: endpoint("models/\(model)"), timeoutInterval: 10)
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        applyAnthropicHeaders(to: &req)
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await session.data(for: req)
        } catch {
            throw InferenceError.transport(error.localizedDescription)
        }
        var limit = Self.unknownMaxOutput
        do {
            try validateHTTP(response, body: data)
            limit = (try? JSONDecoder().decode(ModelInfo.self, from: data))?.maxOutput ?? limit
        } catch InferenceError.httpStatus(let code, _) where code == 404 || code == 405 {
            // Servers that only imitate the API often leave out this request.
        }
        maxOutputs.withLock { $0[model] = limit }
        return limit
    }

    // MARK: - Streaming Messages

    public func streamChat(
        messages: [ChatMessage],
        tools: [ToolDefinition] = [],
        options: ChatRequestOptions = ChatRequestOptions()
    ) -> AsyncThrowingStream<ChatStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    try await self.runStream(messages: messages, tools: tools, options: options, continuation: continuation)
                } catch let error as URLError where error.code == .networkConnectionLost {
                    continuation.finish(throwing: InferenceError.truncatedStream(error.localizedDescription))
                } catch let error as URLError where error.code != .cancelled {
                    continuation.finish(throwing: InferenceError.transport(error.localizedDescription))
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    /// Returns `true` for older Claude models (3.7 / 4.0 / 4.1 / 4.5) that require
    /// `thinking: { type: "enabled", budget_tokens: N }`, and `false` for modern models
    /// (Claude 4.6 / 5.x+) that use `thinking: { type: "adaptive" }`.
    public static func usesLegacyThinkingBudget(model: String) -> Bool {
        let m = model.lowercased()
        let legacyMarkers = [
            "claude-3-7", "claude-3.7",
            "-4-0", "-4.0",
            "-4-1", "-4.1",
            "-4-5", "-4.5",
            "sonnet-4-2025", "opus-4-2025",
        ]
        return legacyMarkers.contains { m.contains($0) }
    }

    /// Returns `true` for Claude 5 and later, which think even when the request doesn't ask for it.
    /// Most of them reject a request to turn thinking off, so low effort is the way to keep them quick.
    public static func thinksByDefault(model: String) -> Bool {
        let name = model.lowercased()
        guard name.contains("claude") else { return false }
        guard let match = name.firstMatch(of: #/claude-(?:[a-z]+-)?(\d+)/#), let major = Int(match.1) else { return true }
        return major >= 5
    }

    /// Encodes a canonical Anthropic `/v1/messages` JSON body with sorted keys, sorted tools,
    /// coalesced same-role turns, and ephemeral prompt-cache breakpoints.
    public static func encodeMessagesBody(
        messages: [ChatMessage],
        tools: [ToolDefinition],
        options: ChatRequestOptions,
        stream: Bool
    ) throws -> Data {
        let model = options.model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !model.isEmpty else {
            throw InferenceError.missingModel
        }

        // 1. Extract system prompts to top-level `system` blocks with cache_control on the last block.
        var systemTexts: [String] = []
        var nonSystemMessages: [ChatMessage] = []
        for msg in messages {
            if case .system(let text) = msg {
                if !text.isEmpty {
                    systemTexts.append(text)
                }
            } else {
                nonSystemMessages.append(msg)
            }
        }

        // 2. Convert & coalesce consecutive same-role messages (Anthropic requires strict user/assistant alternation).
        var rawTurns: [(role: String, blocks: [JSONValue])] = []
        for msg in nonSystemMessages {
            let (role, blocks) = convertMessage(msg)
            guard !blocks.isEmpty else { continue }
            if let lastIdx = rawTurns.indices.last, rawTurns[lastIdx].role == role {
                rawTurns[lastIdx].blocks.append(contentsOf: blocks)
            } else {
                rawTurns.append((role, blocks))
            }
        }

        // Place an ephemeral cache breakpoint on the final content block of the last user turn so
        // Zone 2 conversation history caches across multi-step tool loops and follow-up turns.
        if let lastUserIdx = rawTurns.lastIndex(where: { $0.role == "user" }),
           let lastBlockIdx = rawTurns[lastUserIdx].blocks.indices.last,
           case .object(var blockObj) = rawTurns[lastUserIdx].blocks[lastBlockIdx] {
            blockObj["cache_control"] = .object(["type": .string("ephemeral")])
            rawTurns[lastUserIdx].blocks[lastBlockIdx] = .object(blockObj)
        }

        let encodedMessages: [JSONValue] = rawTurns.map { turn in
            .object([
                "role": .string(turn.role),
                "content": .array(turn.blocks),
            ])
        }

        // 3. Compute `max_tokens` (mandatory for Anthropic) and extended `thinking` configuration.
        let requestedMax = max(1, options.maxTokens ?? unknownMaxOutput)
        var maxTokens = requestedMax
        var root: [String: JSONValue] = [
            "model": .string(model),
            "messages": .array(encodedMessages),
            "stream": .bool(stream),
        ]

        if options.enableThinking, Self.usesLegacyThinkingBudget(model: model) {
            let budget: Int
            if requestedMax <= minThinkingBudgetTokens {
                budget = minThinkingBudgetTokens
                maxTokens = budget + max(256, requestedMax)
            } else {
                budget = min(max(minThinkingBudgetTokens, requestedMax / 2), 16_000)
                maxTokens = max(requestedMax, budget + 1024)
            }
            root["thinking"] = .object([
                "type": .string("enabled"),
                "budget_tokens": .int(budget),
            ])
        } else if options.enableThinking {
            maxTokens = max(requestedMax, thinkingMaxTokensFloor)
            root["thinking"] = .object([
                "type": .string("adaptive"),
            ])
        } else if Self.thinksByDefault(model: model) {
            maxTokens = max(requestedMax, thinkingMaxTokensFloor)
            root["output_config"] = .object([
                "effort": .string("low"),
            ])
        } else if let temperature = options.temperature {
            root["temperature"] = .double(temperature)
        }
        root["max_tokens"] = .int(maxTokens)

        if !systemTexts.isEmpty {
            var sysBlocks: [JSONValue] = systemTexts.enumerated().map { idx, text in
                var obj: [String: JSONValue] = [
                    "type": .string("text"),
                    "text": .string(text),
                ]
                if idx == systemTexts.count - 1 {
                    obj["cache_control"] = .object(["type": .string("ephemeral")])
                }
                return .object(obj)
            }
            if sysBlocks.count == 1, case .object(var single) = sysBlocks[0] {
                single["cache_control"] = .object(["type": .string("ephemeral")])
                sysBlocks[0] = .object(single)
            }
            root["system"] = .array(sysBlocks)
        }

        if !tools.isEmpty {
            let sortedTools = tools.sorted { $0.name < $1.name }
            let encodedTools: [JSONValue] = sortedTools.enumerated().map { idx, tool in
                var obj: [String: JSONValue] = [
                    "name": .string(tool.name),
                    "description": .string(tool.description),
                    "input_schema": tool.parameters,
                ]
                if idx == sortedTools.count - 1 {
                    obj["cache_control"] = .object(["type": .string("ephemeral")])
                }
                return .object(obj)
            }
            root["tools"] = .array(encodedTools)
        }

        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try enc.encode(JSONValue.object(root))
    }

    // MARK: - Internals

    private func endpoint(_ path: String) -> URL {
        baseURL.appendingPathComponent(path)
    }

    private func applyAnthropicHeaders(to request: inout URLRequest) {
        request.setValue(Self.apiVersion, forHTTPHeaderField: "anthropic-version")
        if let apiKey {
            request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        }
    }

    private func validateHTTP(_ response: URLResponse, body: Data) throws {
        guard let http = response as? HTTPURLResponse else {
            throw InferenceError.invalidResponse("non-HTTP response")
        }
        guard (200...299).contains(http.statusCode) else {
            let text = String(decoding: body, as: UTF8.self)
            throw InferenceError.httpStatus(http.statusCode, text)
        }
    }

    private static func convertMessage(_ msg: ChatMessage) -> (role: String, blocks: [JSONValue]) {
        switch msg {
        case .system:
            return ("user", [])

        case .user(let parts):
            var blocks: [JSONValue] = []
            for part in parts {
                switch part {
                case .text(let s):
                    if !s.isEmpty {
                        blocks.append(.object([
                            "type": .string("text"),
                            "text": .string(s),
                        ]))
                    }
                case .imageJPEG(let data):
                    let b64 = data.base64EncodedString()
                    blocks.append(.object([
                        "type": .string("image"),
                        "source": .object([
                            "type": .string("base64"),
                            "media_type": .string("image/jpeg"),
                            "data": .string(b64),
                        ]),
                    ]))
                }
            }
            if blocks.isEmpty {
                blocks.append(.object(["type": .string("text"), "text": .string(" ")]))
            }
            return ("user", blocks)

        case .assistant(let content, let toolCalls, let thinkingBlocks):
            var blocks: [JSONValue] = []
            for tb in thinkingBlocks {
                switch tb {
                case .thinking(let text, let signature):
                    guard tb.isSigned else { continue }
                    blocks.append(.object([
                        "type": .string("thinking"),
                        "thinking": .string(text),
                        "signature": .string(signature),
                    ]))
                case .redacted(let data):
                    blocks.append(.object([
                        "type": .string("redacted_thinking"),
                        "data": .string(data),
                    ]))
                }
            }
            if let content, !content.isEmpty {
                blocks.append(.object([
                    "type": .string("text"),
                    "text": .string(content),
                ]))
            }
            for tc in toolCalls {
                let inputObj: JSONValue = {
                    let trimmed = tc.rawArguments.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty,
                       let data = trimmed.data(using: .utf8),
                       let decoded = try? JSONDecoder().decode(JSONValue.self, from: data),
                       case .object = decoded {
                        return decoded
                    }
                    return .object(tc.arguments.raw)
                }()
                blocks.append(.object([
                    "type": .string("tool_use"),
                    "id": .string(tc.id),
                    "name": .string(tc.name),
                    "input": inputObj,
                ]))
            }
            return ("assistant", blocks)

        case .tool(let callID, _, let content):
            return ("user", [
                .object([
                    "type": .string("tool_result"),
                    "tool_use_id": .string(callID),
                    "content": .string(content),
                ]),
            ])
        }
    }

    private static func normalizeStopReason(_ raw: String?) -> String? {
        guard let raw else { return nil }
        switch raw {
        case "end_turn", "stop_sequence": return "stop"
        case "tool_use": return "tool_calls"
        case "max_tokens", "model_context_window_exceeded": return "length"
        default: return raw
        }
    }

    private func runStream(
        messages: [ChatMessage],
        tools: [ToolDefinition],
        options: ChatRequestOptions,
        continuation: AsyncThrowingStream<ChatStreamEvent, Error>.Continuation
    ) async throws {
        var options = options
        if options.maxTokens == nil { options.maxTokens = try await maxOutput(of: options.model) }
        let body = try Self.encodeMessagesBody(messages: messages, tools: tools, options: options, stream: true)
        var req = URLRequest(url: endpoint("messages"), timeoutInterval: options.silenceLimitSeconds)
        req.httpMethod = "POST"
        req.httpBody = body
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        applyAnthropicHeaders(to: &req)

        let tStart = DispatchTime.now().uptimeNanoseconds
        let (bytes, response): (URLSession.AsyncBytes, URLResponse)
        do {
            (bytes, response) = try await session.bytes(for: req)
        } catch {
            throw InferenceError.transport(error.localizedDescription)
        }

        guard let http = response as? HTTPURLResponse else {
            throw InferenceError.invalidResponse("non-HTTP response")
        }
        if !(200...299).contains(http.statusCode) {
            var errData = Data()
            for try await b in bytes { errData.append(b) }
            throw InferenceError.httpStatus(http.statusCode, String(decoding: errData, as: UTF8.self))
        }

        enum ActiveBlock {
            case text
            case thinking(text: String, signature: String)
            case redactedThinking(data: String)
            case toolUse(id: String, name: String, args: String)
        }

        var parser = SSEParser()
        var content = ""
        var reasoning = ""
        var finishReason: String?
        var refusal: String?
        var sawStop = false
        var promptTokens = 0
        var cachedTokens = 0
        var completionTokens = 0
        var ttftMs: Double?
        var blocksByIndex: [Int: ActiveBlock] = [:]

        func markFirstTokenIfNeeded() {
            if ttftMs == nil {
                let elapsed = Double(DispatchTime.now().uptimeNanoseconds &- tStart) / 1_000_000.0
                ttftMs = (elapsed * 10).rounded() / 10
            }
        }

        func handleSSEPayload(_ jsonString: String) throws {
            let data = Data(jsonString.utf8)
            let event: AnthropicStreamEvent
            do {
                event = try JSONDecoder().decode(AnthropicStreamEvent.self, from: data)
            } catch {
                throw InferenceError.invalidResponse("malformed Anthropic SSE chunk: \(error.localizedDescription) — \(jsonString.prefix(160))")
            }

            switch event.type {
            case "ping":
                return

            case "error":
                let msg = event.error?.message ?? event.error?.type ?? "unknown Anthropic stream error"
                throw InferenceError.serverError(msg)

            case "message_start":
                if let u = event.message?.usage {
                    let uncached = u.input_tokens ?? 0
                    let cacheCreate = u.cache_creation_input_tokens ?? 0
                    let cacheRead = u.cache_read_input_tokens ?? 0
                    promptTokens = uncached + cacheCreate + cacheRead
                    cachedTokens = cacheRead
                    if let out = u.output_tokens {
                        completionTokens = out
                    }
                }

            case "content_block_start":
                guard let idx = event.index, let block = event.content_block else { return }
                switch block.type {
                case "text":
                    blocksByIndex[idx] = .text
                    if let initial = block.text, !initial.isEmpty {
                        markFirstTokenIfNeeded()
                        content.append(initial)
                        continuation.yield(.textDelta(initial))
                    }
                case "thinking":
                    let initial = block.thinking ?? ""
                    let sig = block.signature ?? ""
                    blocksByIndex[idx] = .thinking(text: initial, signature: sig)
                    if !initial.isEmpty {
                        markFirstTokenIfNeeded()
                        reasoning.append(initial)
                        continuation.yield(.reasoningDelta(initial))
                    }
                case "redacted_thinking":
                    blocksByIndex[idx] = .redactedThinking(data: block.data ?? "")
                case "tool_use":
                    markFirstTokenIfNeeded()
                    let id = block.id ?? "toolu_\(idx)"
                    let name = block.name ?? ""
                    blocksByIndex[idx] = .toolUse(id: id, name: name, args: "")
                default:
                    break
                }

            case "content_block_delta":
                guard let idx = event.index, let delta = event.delta else { return }
                switch delta.type {
                case "text_delta":
                    if let text = delta.text, !text.isEmpty {
                        markFirstTokenIfNeeded()
                        content.append(text)
                        continuation.yield(.textDelta(text))
                    }
                case "thinking_delta":
                    if let t = delta.thinking, !t.isEmpty {
                        markFirstTokenIfNeeded()
                        reasoning.append(t)
                        continuation.yield(.reasoningDelta(t))
                        if case .thinking(var curText, let curSig) = blocksByIndex[idx] {
                            curText.append(t)
                            blocksByIndex[idx] = .thinking(text: curText, signature: curSig)
                        } else {
                            blocksByIndex[idx] = .thinking(text: t, signature: "")
                        }
                    }
                case "signature_delta":
                    if let sig = delta.signature, !sig.isEmpty {
                        if case .thinking(let curText, var curSig) = blocksByIndex[idx] {
                            curSig.append(sig)
                            blocksByIndex[idx] = .thinking(text: curText, signature: curSig)
                        }
                    }
                case "input_json_delta":
                    if let partial = delta.partial_json, !partial.isEmpty {
                        markFirstTokenIfNeeded()
                        if case .toolUse(let id, let name, var args) = blocksByIndex[idx] {
                            args.append(partial)
                            blocksByIndex[idx] = .toolUse(id: id, name: name, args: args)
                        }
                    }
                default:
                    break
                }

            case "content_block_stop":
                return

            case "message_delta":
                if let sr = event.delta?.stop_reason {
                    finishReason = Self.normalizeStopReason(sr)
                    if sr == "refusal" {
                        let details = event.delta?.stop_details
                        refusal = details?.explanation ?? details?.category ?? "no reason given"
                    }
                }
                if let u = event.usage {
                    if let out = u.output_tokens {
                        completionTokens = out
                    }
                    if let cacheRead = u.cache_read_input_tokens, cacheRead > cachedTokens {
                        cachedTokens = cacheRead
                    }
                }

            case "message_stop":
                sawStop = true

            default:
                return
            }
        }

        var lineBuf = Data()
        lineBuf.reserveCapacity(4096)
        for try await byte in bytes {
            try Task.checkCancellation()
            lineBuf.append(byte)
            if byte == 0x0A {
                let events = parser.feed(lineBuf)
                lineBuf.removeAll(keepingCapacity: true)
                for ev in events {
                    if case .data(let payload) = ev {
                        try handleSSEPayload(payload)
                    }
                }
            }
        }
        if !lineBuf.isEmpty {
            for ev in parser.feed(lineBuf) {
                if case .data(let payload) = ev {
                    try handleSSEPayload(payload)
                }
            }
        }
        // Whatever follows the last blank line may be half an event. Dropping it hides nothing: the check below
        // reports a reply that is incomplete without it.
        for ev in parser.finish() {
            if case .data(let payload) = ev {
                do { try handleSSEPayload(payload) } catch InferenceError.invalidResponse {}
            }
        }

        // A tool call can arrive complete and still be part of a declined reply, so nothing in it is used.
        if let refusal {
            throw InferenceError.refused(refusal)
        }
        if !sawStop && finishReason == nil {
            throw InferenceError.truncatedStream("Anthropic stream closed prematurely without message_stop or stop_reason")
        }

        var parsedCalls: [ToolCall] = []
        var thinkingBlocks: [ThinkingBlock] = []
        for idx in blocksByIndex.keys.sorted() {
            switch blocksByIndex[idx]! {
            case .text:
                break
            case .thinking(let text, let signature):
                if !signature.isEmpty {
                    thinkingBlocks.append(.thinking(text: text, signature: signature))
                }
            case .redactedThinking(let data):
                if !data.isEmpty {
                    thinkingBlocks.append(.redacted(data: data))
                }
            case .toolUse(let id, let name, let args):
                let parsed = ToolCall.parseCapturingError(id: id, name: name, rawArguments: args)
                parsedCalls.append(parsed)
            }
        }

        if finishReason == nil && content.isEmpty && parsedCalls.isEmpty {
            throw InferenceError.truncatedStream("Anthropic stream ended with empty response and no stop_reason")
        }

        let usage = TokenUsage(
            promptTokens: promptTokens,
            completionTokens: completionTokens,
            totalTokens: promptTokens + completionTokens,
            cachedTokens: cachedTokens
        )
        let totalMs = (Double(DispatchTime.now().uptimeNanoseconds &- tStart) / 1_000_000.0 * 10).rounded() / 10
        let final = ChatResponse(
            content: content,
            reasoning: reasoning,
            thinkingBlocks: thinkingBlocks,
            toolCalls: parsedCalls,
            finishReason: finishReason,
            usage: usage,
            ttftMs: ttftMs,
            totalMs: totalMs
        )
        continuation.yield(.completed(final))
        continuation.finish()
    }
}

// MARK: - Private Anthropic SSE Wire Decoders

private struct AnthropicStreamEvent: Decodable {
    struct Usage: Decodable {
        let input_tokens: Int?
        let output_tokens: Int?
        let cache_creation_input_tokens: Int?
        let cache_read_input_tokens: Int?
    }

    struct Message: Decodable {
        let usage: Usage?
    }

    struct ContentBlock: Decodable {
        let type: String
        let text: String?
        let thinking: String?
        let signature: String?
        let data: String?
        let id: String?
        let name: String?
    }

    struct StopDetails: Decodable {
        let category: String?
        let explanation: String?
    }

    struct Delta: Decodable {
        let type: String?
        let text: String?
        let thinking: String?
        let signature: String?
        let partial_json: String?
        let stop_reason: String?
        let stop_details: StopDetails?
    }

    struct ErrorDetail: Decodable {
        let type: String?
        let message: String?
    }

    let type: String
    let index: Int?
    let message: Message?
    let content_block: ContentBlock?
    let delta: Delta?
    let usage: Usage?
    let error: ErrorDetail?
}
