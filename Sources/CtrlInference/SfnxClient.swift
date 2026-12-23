import CtrlCore
import Foundation

/// Pure-Swift OpenAI-compatible HTTP/2 + SSE client tailored to `sfnx` (`qwen4-35b-a3b`).
///
/// Enforces:
/// - `connectionProxyDictionary = [:]` (never routes LAN inference through system proxies)
/// - Explicit `"chat_template_kwargs": {"enable_thinking": ...}` on every request
/// - Canonical sorted-key JSON encoding + sorted tool order for 100% Zone 0 prefix KV-cache invariance
/// - `usage.prompt_tokens_details.cached_tokens` telemetry extraction
/// - Defensive tool-argument coercion via `ToolCall.parse`
public final class SfnxClient: @unchecked Sendable {
    public let baseURL: URL
    public let session: URLSession

    public init(baseURL: URL = Ctrl.defaultServerURL, sessionConfiguration: URLSessionConfiguration? = nil) {
        self.baseURL = baseURL
        let cfg = sessionConfiguration ?? Self.makeLANConfiguration()
        self.session = URLSession(configuration: cfg)
    }

    /// URLSessionConfiguration that bypasses macOS system proxies for direct LAN connections.
    /// `waitsForConnectivity = true` allows macOS 15+/26 Local Network privacy (`nehelper`) to
    /// authorize the first LAN connection cleanly instead of failing immediately with `-1009 offline`.
    /// Default resource timeout is 300 s so per-request `timeoutSeconds` (e.g. 60 s vision/thinking)
    /// governs the actual deadline instead of cutting off every reply at 25 s.
    public static func makeLANConfiguration(resourceTimeoutSeconds: TimeInterval = 300) -> URLSessionConfiguration {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.connectionProxyDictionary = [:]
        cfg.waitsForConnectivity = true
        cfg.timeoutIntervalForRequest = 60
        cfg.timeoutIntervalForResource = max(8, resourceTimeoutSeconds)
        cfg.httpMaximumConnectionsPerHost = 4
        return cfg
    }

    // MARK: - Model Discovery

    public func listModels(timeoutSeconds: TimeInterval = 10) async throws -> [ModelInfo] {
        let url = endpoint("models")
        var req = URLRequest(url: url, timeoutInterval: timeoutSeconds)
        req.httpMethod = "GET"
        req.setValue("application/json", forHTTPHeaderField: "Accept")

        // M11: Bound connectivity wait to the requested probe timeout while preserving injected protocolClasses.
        let probeCfg = (session.configuration.copy() as? URLSessionConfiguration) ?? Self.makeLANConfiguration(resourceTimeoutSeconds: timeoutSeconds)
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
            throw InferenceError.invalidResponse("failed to decode /models: \(error) — body: \(preview)")
        }
    }

    // MARK: - Streaming Chat Completions

    public func streamChat(
        messages: [ChatMessage],
        tools: [ToolDefinition] = [],
        options: ChatRequestOptions = ChatRequestOptions()
    ) -> AsyncThrowingStream<ChatStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    try await self.runStream(messages: messages, tools: tools, options: options, continuation: continuation)
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    /// Convenience non-streaming collector built on top of `streamChat` so TTFT is always measured accurately.
    public func chat(
        messages: [ChatMessage],
        tools: [ToolDefinition] = [],
        options: ChatRequestOptions = ChatRequestOptions()
    ) async throws -> ChatResponse {
        var final: ChatResponse?
        for try await event in streamChat(messages: messages, tools: tools, options: options) {
            if case .completed(let resp) = event {
                final = resp
            }
        }
        guard let final else {
            throw InferenceError.invalidResponse("stream ended without completion event")
        }
        return final
    }

    /// Encodes a canonical chat-completion JSON body (sorted keys, sorted tools, explicit `enable_thinking`).
    /// Public so unit tests can assert byte-for-byte prefix invariance across turns.
    public static func encodeChatBody(
        messages: [ChatMessage],
        tools: [ToolDefinition],
        options: ChatRequestOptions,
        stream: Bool
    ) throws -> Data {
        var root: [String: JSONValue] = [
            "model": .string(options.model),
            "messages": .array(messages.map(encodeMessage)),
            "stream": .bool(stream),
            "chat_template_kwargs": .object([
                "enable_thinking": .bool(options.enableThinking),
            ]),
        ]
        if stream {
            root["stream_options"] = .object(["include_usage": .bool(true)])
        }
        if let maxTokens = options.maxTokens {
            root["max_tokens"] = .int(maxTokens)
        }
        if let temperature = options.temperature {
            root["temperature"] = .double(temperature)
        }
        if !tools.isEmpty {
            let sortedTools = tools.sorted { $0.name < $1.name }
            root["tools"] = .array(sortedTools.map { $0.toJSONValue() })
        }

        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try enc.encode(JSONValue.object(root))
    }

    // MARK: - Internals

    private func endpoint(_ path: String) -> URL {
        baseURL.appendingPathComponent(path)
    }

    private func performData(_ req: URLRequest) async throws -> (Data, URLResponse) {
        do {
            return try await session.data(for: req)
        } catch {
            throw InferenceError.transport(error.localizedDescription)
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

    private func runStream(
        messages: [ChatMessage],
        tools: [ToolDefinition],
        options: ChatRequestOptions,
        continuation: AsyncThrowingStream<ChatStreamEvent, Error>.Continuation
    ) async throws {
        let body = try Self.encodeChatBody(messages: messages, tools: tools, options: options, stream: true)
        var req = URLRequest(url: endpoint("chat/completions"), timeoutInterval: options.timeoutSeconds)
        req.httpMethod = "POST"
        req.httpBody = body
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("text/event-stream", forHTTPHeaderField: "Accept")

        let tStart = DispatchTime.now().uptimeNanoseconds
        // Enforce a per-request total stream deadline matching at least `options.timeoutSeconds` (and honoring
        // any stricter session resource timeout), so slow thinking/vision streams aren't clipped at 25 s.
        let streamDeadlineNanos: UInt64 = {
            let secs = max(1.0, options.timeoutSeconds)
            return tStart &+ UInt64(secs * 1_000_000_000)
        }()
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

        var parser = SSEParser()
        var content = ""
        var reasoning = ""
        var finishReason: String?
        var sawDone = false
        var usage = TokenUsage()
        var ttftMs: Double?
        var toolAccum: [Int: (id: String, name: String, args: String)] = [:]

        func markFirstTokenIfNeeded() {
            if ttftMs == nil {
                let elapsed = Double(DispatchTime.now().uptimeNanoseconds &- tStart) / 1_000_000.0
                ttftMs = (elapsed * 10).rounded() / 10
            }
        }

        func handleSSEPayload(_ jsonString: String) throws {
            let data = Data(jsonString.utf8)
            let chunk: StreamChunk
            do {
                chunk = try JSONDecoder().decode(StreamChunk.self, from: data)
            } catch {
                throw InferenceError.invalidResponse("malformed SSE chunk: \(error.localizedDescription) — \(jsonString.prefix(160))")
            }

            if let errMsg = chunk.errorMessage {
                throw InferenceError.serverError(errMsg)
            }

            if let u = chunk.usage {
                usage = TokenUsage(
                    promptTokens: u.prompt_tokens ?? usage.promptTokens,
                    completionTokens: u.completion_tokens ?? usage.completionTokens,
                    totalTokens: u.total_tokens ?? usage.totalTokens,
                    cachedTokens: u.prompt_tokens_details?.cached_tokens ?? usage.cachedTokens
                )
            }

            guard let choice = chunk.choices?.first else { return }
            if let fr = choice.finish_reason { finishReason = fr }

            if let delta = choice.delta {
                if let rc = delta.reasoning_content, !rc.isEmpty {
                    markFirstTokenIfNeeded()
                    reasoning.append(rc)
                    continuation.yield(.reasoningDelta(rc))
                }
                if let text = delta.content, !text.isEmpty {
                    markFirstTokenIfNeeded()
                    content.append(text)
                    continuation.yield(.textDelta(text))
                }
                if let tcs = delta.tool_calls {
                    for tc in tcs {
                        markFirstTokenIfNeeded()
                        let idx = tc.index ?? 0
                        var cur = toolAccum[idx] ?? (id: "", name: "", args: "")
                        if let id = tc.id, !id.isEmpty { cur.id = id }
                        if let name = tc.function?.name, !name.isEmpty { cur.name.append(name) }
                        if let args = tc.function?.arguments, !args.isEmpty { cur.args.append(args) }
                        toolAccum[idx] = cur
                    }
                }
            }
        }

        // Read line-by-line bytes in chunks to avoid per-byte overhead
        var lineBuf = Data()
        lineBuf.reserveCapacity(4096)
        for try await byte in bytes {
            try Task.checkCancellation()
            if DispatchTime.now().uptimeNanoseconds > streamDeadlineNanos {
                throw InferenceError.transport("The request timed out after \(Int(options.timeoutSeconds))s.")
            }
            lineBuf.append(byte)
            if byte == 0x0A {
                let events = parser.feed(lineBuf)
                lineBuf.removeAll(keepingCapacity: true)
                for ev in events {
                    switch ev {
                    case .data(let payload): try handleSSEPayload(payload)
                    case .done: sawDone = true
                    }
                }
            }
        }
        if !lineBuf.isEmpty {
            for ev in parser.feed(lineBuf) {
                switch ev {
                case .data(let payload): try handleSSEPayload(payload)
                case .done: sawDone = true
                }
            }
        }
        for ev in parser.finish() {
            switch ev {
            case .data(let payload): try handleSSEPayload(payload)
            case .done: sawDone = true
            }
        }

        // Fail loudly if the connection dropped mid-stream without [DONE] or a terminal finish_reason.
        if !sawDone && finishReason == nil {
            throw InferenceError.truncatedStream("stream closed prematurely without [DONE] or finish_reason")
        }
        if finishReason == nil && content.isEmpty && toolAccum.isEmpty {
            throw InferenceError.truncatedStream("stream ended with empty response and no finish_reason")
        }

        let sortedIndices = toolAccum.keys.sorted()
        var parsedCalls: [ToolCall] = []
        parsedCalls.reserveCapacity(sortedIndices.count)
        for idx in sortedIndices {
            let entry = toolAccum[idx]!
            let callID = entry.id.isEmpty ? "call_\(idx)" : entry.id
            let parsed = ToolCall.parseCapturingError(id: callID, name: entry.name, rawArguments: entry.args)
            parsedCalls.append(parsed)
        }

        let totalMs = (Double(DispatchTime.now().uptimeNanoseconds &- tStart) / 1_000_000.0 * 10).rounded() / 10
        let final = ChatResponse(
            content: content,
            reasoning: reasoning,
            toolCalls: parsedCalls,
            finishReason: finishReason,
            usage: usage,
            ttftMs: ttftMs,
            totalMs: totalMs
        )
        continuation.yield(.completed(final))
        continuation.finish()
    }

    private static func encodeMessage(_ msg: ChatMessage) -> JSONValue {
        switch msg {
        case .system(let text):
            return .object(["role": .string("system"), "content": .string(text)])

        case .user(let parts):
            if parts.count == 1, case .text(let s) = parts[0] {
                return .object(["role": .string("user"), "content": .string(s)])
            }
            let encodedParts: [JSONValue] = parts.map { part in
                switch part {
                case .text(let s):
                    return .object(["type": .string("text"), "text": .string(s)])
                case .imageJPEG(let data):
                    let b64 = data.base64EncodedString()
                    return .object([
                        "type": .string("image_url"),
                        "image_url": .object(["url": .string("data:image/jpeg;base64,\(b64)")]),
                    ])
                }
            }
            return .object(["role": .string("user"), "content": .array(encodedParts)])

        case .assistant(let content, let toolCalls):
            var obj: [String: JSONValue] = ["role": .string("assistant")]
            if let content {
                obj["content"] = .string(content)
            } else {
                obj["content"] = .null
            }
            if !toolCalls.isEmpty {
                obj["tool_calls"] = .array(toolCalls.map { tc in
                    .object([
                        "id": .string(tc.id),
                        "type": .string("function"),
                        "function": .object([
                            "name": .string(tc.name),
                            "arguments": .string(tc.rawArguments),
                        ]),
                    ])
                })
            }
            return .object(obj)

        case .tool(let callID, let name, let content):
            return .object([
                "role": .string("tool"),
                "tool_call_id": .string(callID),
                "name": .string(name),
                "content": .string(content),
            ])
        }
    }
}

// MARK: - Private SSE Wire Decoders

private struct StreamChunk: Decodable {
    struct Choice: Decodable {
        struct Delta: Decodable {
            struct ToolCallDelta: Decodable {
                struct FunctionDelta: Decodable {
                    let name: String?
                    let arguments: String?
                }
                let index: Int?
                let id: String?
                let function: FunctionDelta?
            }
            let content: String?
            let reasoning_content: String?
            let tool_calls: [ToolCallDelta]?
        }
        let delta: Delta?
        let finish_reason: String?
    }
    struct Usage: Decodable {
        struct PromptDetails: Decodable {
            let cached_tokens: Int?
        }
        let prompt_tokens: Int?
        let completion_tokens: Int?
        let total_tokens: Int?
        let prompt_tokens_details: PromptDetails?
    }

    enum ErrorPayload: Decodable {
        case string(String)
        case object(message: String)

        init(from decoder: Decoder) throws {
            if let s = try? decoder.singleValueContainer().decode(String.self) {
                self = .string(s)
                return
            }
            struct Obj: Decodable {
                let message: String?
                let type: String?
            }
            let o = try Obj(from: decoder)
            self = .object(message: o.message ?? o.type ?? "unknown server error")
        }

        var text: String {
            switch self {
            case .string(let s): return s
            case .object(let m): return m
            }
        }
    }

    let choices: [Choice]?
    let usage: Usage?
    let error: ErrorPayload?

    var errorMessage: String? { error?.text }
}
