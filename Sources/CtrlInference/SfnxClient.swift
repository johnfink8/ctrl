import CryptoKit
import CtrlCore
import Foundation
import Synchronization

/// Backward-compatible alias for `OpenAIClient`.
public typealias SfnxClient = OpenAIClient

/// Pure-Swift OpenAI-compatible HTTP/2 + SSE client supporting local/LAN servers
/// (`llama-server`, `vLLM`, `Ollama`, `LM Studio`, `sfnx`) and remote APIs
/// (`OpenAI`, `OpenRouter`, `Gemini OpenAI-compatible`, custom gateways).
///
/// Enforces:
/// - Optional `Authorization: Bearer <key>` header on all requests when configured
/// - Direct LAN proxy bypass (`connectionProxyDictionary = [:]`) ONLY for local/LAN hosts;
///   preserves macOS system proxies for remote/cloud endpoints
/// - Configurable `chat_template_kwargs.enable_thinking` emission (omitted on remote/standard OpenAI endpoints)
/// - Canonical sorted-key JSON encoding + sorted tool order for prefix KV-cache invariance
/// - `usage.prompt_tokens_details.cached_tokens` telemetry extraction
/// - Defensive tool-argument coercion via `ToolCall.parse`
public final class OpenAIClient: InferenceClient, @unchecked Sendable {
    public let baseURL: URL
    public let apiKey: String?
    public let thinkingParameterStyle: ThinkingParameterStyle
    /// What this server calls the model's reasoning. It goes back under the same name.
    private let reasoningField = Mutex("reasoning_content")
    let keptPictures = Mutex(KeptPictures())
    public let session: URLSession

    public init(
        baseURL: URL = Ctrl.defaultServerURL,
        apiKey: String? = nil,
        thinkingParameterStyle: ThinkingParameterStyle = .auto,
        sessionConfiguration: URLSessionConfiguration? = nil
    ) {
        self.baseURL = baseURL
        self.apiKey = APIEndpointAuth.normalizedAPIKey(apiKey)
        self.thinkingParameterStyle = thinkingParameterStyle
        let cfg = sessionConfiguration ?? Self.makeSessionConfiguration(for: baseURL)
        self.session = URLSession(configuration: cfg)
    }

    /// URLSessionConfiguration tailored to `baseURL`:
    /// - For local/LAN hosts, clears `connectionProxyDictionary` so macOS system proxies never intercept
    ///   direct LAN traffic.
    /// - For remote/cloud hosts, preserves macOS system proxy settings.
    /// - Nothing limits how long a reply may take: only silence from the server ends a request.
    public static func makeSessionConfiguration(for baseURL: URL) -> URLSessionConfiguration {
        let cfg = URLSessionConfiguration.ephemeral
        if APIEndpointAuth.isLocalOrLANHost(baseURL) {
            cfg.connectionProxyDictionary = [:]
        }
        cfg.httpMaximumConnectionsPerHost = 4
        return cfg
    }

    // MARK: - Model Discovery

    public func listModels(timeoutSeconds: TimeInterval = 10) async throws -> [ModelInfo] {
        let url = endpoint("models")
        var req = URLRequest(url: url, timeoutInterval: timeoutSeconds)
        req.httpMethod = "GET"
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        applyAuthorization(to: &req)

        let probeCfg = (session.configuration.copy() as? URLSessionConfiguration)
            ?? Self.makeSessionConfiguration(for: baseURL)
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

    /// Encodes a canonical chat-completion JSON body (sorted keys, sorted tools, optional `enable_thinking`).
    /// Public so unit tests can assert byte-for-byte prefix invariance across turns.
    public static func encodeChatBody(
        messages: [ChatMessage],
        tools: [ToolDefinition],
        options: ChatRequestOptions,
        stream: Bool,
        includeChatTemplateKwargs: Bool = true,
        isOpenAI: Bool = false,
        reasoningField: String = "reasoning_content",
        pictureIDs: [SHA256Digest: String] = [:]
    ) throws -> Data {
        let model = options.model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !model.isEmpty else {
            throw InferenceError.missingModel
        }
        var root: [String: JSONValue] = [
            "model": .string(model),
            "messages": .array(messages.map { encodeMessage($0, reasoningField: reasoningField, pictureIDs: pictureIDs) }),
            "stream": .bool(stream),
        ]
        if includeChatTemplateKwargs {
            root["chat_template_kwargs"] = .object([
                "enable_thinking": .bool(options.enableThinking),
            ])
        }
        if stream {
            root["stream_options"] = .object(["include_usage": .bool(true)])
        }
        if let maxTokens = options.maxTokens {
            // OpenAI's own models reject `max_tokens`; most compatible servers know nothing else.
            root[isOpenAI ? "max_completion_tokens" : "max_tokens"] = .int(maxTokens)
        }
        if isOpenAI, !tools.isEmpty, needsReasoningOffForTools(model: model) {
            root["reasoning_effort"] = .string("none")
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

    /// GPT-5 and later take tools on Chat Completions only with reasoning off; earlier models reject the setting.
    static func needsReasoningOffForTools(model: String) -> Bool {
        let name = model.lowercased()
        return name.hasPrefix("gpt-") && !name.hasPrefix("gpt-3") && !name.hasPrefix("gpt-4")
    }

    // MARK: - Internals

    func endpoint(_ path: String) -> URL {
        baseURL.appendingPathComponent(path)
    }

    func applyAuthorization(to request: inout URLRequest) {
        if let apiKey {
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }
    }

    func performData(_ req: URLRequest) async throws -> (Data, URLResponse) {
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

    /// Asks with the pictures named by their ids, and sends them again if the server no longer has them: it deletes those that nobody
    /// named for a while.
    private func openStream(messages: [ChatMessage], tools: [ToolDefinition], options: ChatRequestOptions) async throws -> URLSession.AsyncBytes {
        func ask(_ ids: [SHA256Digest: String]) async throws -> URLSession.AsyncBytes {
            try await post(messages: messages, tools: tools, options: options, pictureIDs: ids)
        }
        let ids = try await pictureIDs(for: messages, options: options)
        do {
            return try await ask(ids)
        } catch let error as InferenceError where !ids.isEmpty {
            if case .httpStatus(500..., _) = error {
                // The server may have failed at reading them.
                forgetPictures(ids)
                throw error
            }
            guard error.refusesPictureID else { throw error }
            CtrlLogger.shared.info("inference", "The server no longer has some of \(ids.count) pictures, sending them again: \(error)")
            forgetPictures(ids)
        }
        let newIDs = try await pictureIDs(for: messages, options: options)
        do {
            return try await ask(newIDs)
        } catch let error as InferenceError where !newIDs.isEmpty && error.refusesPictureID {
            CtrlLogger.shared.warn("inference", "The server refuses pictures it just took, so they go along whole: \(error)")
            stopNamingPictures()
        }
        return try await ask([:])
    }

    private func post(
        messages: [ChatMessage],
        tools: [ToolDefinition],
        options: ChatRequestOptions,
        pictureIDs: [SHA256Digest: String]
    ) async throws -> URLSession.AsyncBytes {
        let body = try Self.encodeChatBody(
            messages: messages,
            tools: tools,
            options: options,
            stream: true,
            includeChatTemplateKwargs: thinkingParameterStyle.shouldSendChatTemplateKwargs(for: baseURL),
            isOpenAI: baseURL.host()?.lowercased() == "api.openai.com",
            reasoningField: reasoningField.withLock { $0 },
            pictureIDs: pictureIDs
        )
        var req = URLRequest(url: endpoint("chat/completions"), timeoutInterval: options.silenceLimitSeconds)
        req.httpMethod = "POST"
        req.httpBody = body
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        applyAuthorization(to: &req)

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
        return bytes
    }

    private func runStream(
        messages: [ChatMessage],
        tools: [ToolDefinition],
        options: ChatRequestOptions,
        continuation: AsyncThrowingStream<ChatStreamEvent, Error>.Continuation
    ) async throws {
        let tStart = DispatchTime.now().uptimeNanoseconds
        let bytes = try await openStream(messages: messages, tools: tools, options: options)

        var parser = SSEParser()
        var content = ""
        var reasoning = ""
        var finishReason: String?
        var sawDone = false
        var usage = TokenUsage()
        var ttftMs: Double?
        var toolAccum: [Int: (id: String, name: String, args: String, extra: JSONValue?)] = [:]

        /// Gemini can leave out the index, which would merge parallel calls into one.
        func toolSlot(withoutIndexFor id: String?) -> Int {
            let last = toolAccum.keys.max()
            guard let id, !id.isEmpty else { return last ?? 0 }
            return toolAccum.first { $0.value.id == id }?.key ?? (last ?? -1) + 1
        }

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
                if let rc = delta.reasoning_content ?? delta.reasoning, !rc.isEmpty {
                    if reasoning.isEmpty {
                        reasoningField.withLock { $0 = delta.reasoning_content == nil ? "reasoning" : "reasoning_content" }
                    }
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
                        let idx = tc.index ?? toolSlot(withoutIndexFor: tc.id)
                        var cur = toolAccum[idx] ?? (id: "", name: "", args: "", extra: nil)
                        if let id = tc.id, !id.isEmpty { cur.id = id }
                        if let name = tc.function?.name, !name.isEmpty { cur.name.append(name) }
                        if let args = tc.function?.arguments, !args.isEmpty { cur.args.append(args) }
                        if let extra = tc.extra_content { cur.extra = extra }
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
        // Whatever follows the last blank line may be half an event. Dropping it hides nothing: the check below
        // reports a reply that is incomplete without it.
        for ev in parser.finish() {
            switch ev {
            case .data(let payload):
                do { try handleSSEPayload(payload) } catch InferenceError.invalidResponse {}
            case .done: sawDone = true
            }
        }

        if finishReason == "content_filter" {
            throw InferenceError.refused("the provider's content filter stopped the reply")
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
            var parsed = ToolCall.parseCapturingError(id: callID, name: entry.name, rawArguments: entry.args)
            parsed.extraContent = entry.extra
            parsedCalls.append(parsed)
        }

        let totalMs = (Double(DispatchTime.now().uptimeNanoseconds &- tStart) / 1_000_000.0 * 10).rounded() / 10
        let final = ChatResponse(
            content: content,
            reasoning: reasoning,
            thinkingBlocks: reasoning.isEmpty ? [] : [.thinking(text: reasoning, signature: "")],
            toolCalls: parsedCalls,
            finishReason: finishReason,
            usage: usage,
            ttftMs: ttftMs,
            totalMs: totalMs
        )
        continuation.yield(.completed(final))
        continuation.finish()
    }

    private static func encodeMessage(_ msg: ChatMessage, reasoningField: String, pictureIDs: [SHA256Digest: String]) -> JSONValue {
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
                    if !pictureIDs.isEmpty, let id = pictureIDs[SHA256.hash(data: data)] { return namedPicture(id: id) }
                    let b64 = data.base64EncodedString()
                    return .object([
                        "type": .string("image_url"),
                        "image_url": .object(["url": .string("data:image/jpeg;base64,\(b64)")]),
                    ])
                }
            }
            return .object(["role": .string("user"), "content": .array(encodedParts)])

        case .assistant(let content, let toolCalls, let thinkingBlocks):
            var obj: [String: JSONValue] = ["role": .string("assistant")]
            if let content {
                obj["content"] = .string(content)
            } else {
                obj["content"] = .null
            }
            let thinking = thinkingBlocks.compactMap { if case .thinking(let text, _) = $0 { text } else { nil } }.joined()
            if !thinking.isEmpty { obj[reasoningField] = .string(thinking) }
            if !toolCalls.isEmpty {
                obj["tool_calls"] = .array(toolCalls.map { tc in
                    var call: [String: JSONValue] = [
                        "id": .string(tc.id),
                        "type": .string("function"),
                        "function": .object([
                            "name": .string(tc.name),
                            "arguments": .string(tc.rawArguments),
                        ]),
                    ]
                    call["extra_content"] = tc.extraContent
                    return .object(call)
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
                let extra_content: JSONValue?
            }
            let content: String?
            let reasoning_content: String?
            let reasoning: String?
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
