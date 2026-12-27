import CtrlCore
import Foundation

// MARK: - Model Discovery

public struct ModelInfo: Codable, Equatable, Sendable {
    public var id: String
    public var status: String?
    public var nCtx: Int?
    /// The most the model can write in one reply, for servers that say so.
    public var maxOutput: Int?
    public var inputModalities: [String]
    public var outputModalities: [String]
    public var thinkingOff: Bool?

    public init(
        id: String,
        status: String? = nil,
        nCtx: Int? = nil,
        maxOutput: Int? = nil,
        inputModalities: [String] = [],
        outputModalities: [String] = [],
        thinkingOff: Bool? = nil
    ) {
        self.id = id
        self.status = status
        self.nCtx = nCtx
        self.maxOutput = maxOutput
        self.inputModalities = inputModalities
        self.outputModalities = outputModalities
        self.thinkingOff = thinkingOff
    }

    public var supportsVision: Bool {
        inputModalities.contains("image")
    }

    enum CodingKeys: String, CodingKey {
        case id
        case status
        case meta
        case architecture
        case nCtx = "n_ctx"
        case maxInput = "max_input_tokens"
        case maxOutput = "max_tokens"
        case inputModalities = "input_modalities"
        case outputModalities = "output_modalities"
        case thinkingOff = "thinking_off"
    }

    private struct StatusObject: Decodable {
        let value: String?
    }

    private struct MetaObject: Decodable {
        let n_ctx: Int?
        let thinking_off: Bool?
    }

    private struct ArchitectureObject: Decodable {
        let input_modalities: [String]?
        let output_modalities: [String]?
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        if let s = try? c.decodeIfPresent(String.self, forKey: .status) {
            status = s
        } else if let obj = try? c.decodeIfPresent(StatusObject.self, forKey: .status) {
            status = obj.value
        } else {
            status = nil
        }
        let meta = try? c.decodeIfPresent(MetaObject.self, forKey: .meta)
        let arch = try? c.decodeIfPresent(ArchitectureObject.self, forKey: .architecture)
        nCtx = (try? c.decodeIfPresent(Int.self, forKey: .nCtx)) ?? meta?.n_ctx ?? (try? c.decodeIfPresent(Int.self, forKey: .maxInput))
        maxOutput = try? c.decodeIfPresent(Int.self, forKey: .maxOutput)
        thinkingOff = (try? c.decodeIfPresent(Bool.self, forKey: .thinkingOff)) ?? meta?.thinking_off
        inputModalities = (try? c.decodeIfPresent([String].self, forKey: .inputModalities))
            ?? arch?.input_modalities ?? []
        outputModalities = (try? c.decodeIfPresent([String].self, forKey: .outputModalities))
            ?? arch?.output_modalities ?? []
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encodeIfPresent(status, forKey: .status)
        try c.encodeIfPresent(nCtx, forKey: .nCtx)
        try c.encodeIfPresent(maxOutput, forKey: .maxOutput)
        try c.encode(inputModalities, forKey: .inputModalities)
        try c.encode(outputModalities, forKey: .outputModalities)
        try c.encodeIfPresent(thinkingOff, forKey: .thinkingOff)
    }
}

// MARK: - Chat Messages & Tools

public enum ContentPart: Equatable, Sendable {
    case text(String)
    case imageJPEG(Data)
}

public struct ToolCall: Equatable, Sendable {
    public var id: String
    public var name: String
    public var rawArguments: String
    public var arguments: ToolArguments
    /// Non-nil when the model emitted malformed JSON arguments; lets `TurnCoordinator` return
    /// a structured tool error so the model self-corrects on the next step instead of crashing the turn.
    public var parseError: String?
    /// Provider data that must go back with the call. Gemini 3 rejects the next request without its thought signature.
    public var extraContent: JSONValue?

    public init(id: String, name: String, rawArguments: String, arguments: ToolArguments, parseError: String? = nil) {
        self.id = id
        self.name = name
        self.rawArguments = rawArguments
        self.arguments = arguments
        self.parseError = parseError
    }

    /// Strict parser that throws `InferenceError.invalidToolArguments` on malformed JSON.
    public static func parse(id: String, name: String, rawArguments: String) throws -> ToolCall {
        let trimmed = rawArguments.trimmingCharacters(in: .whitespacesAndNewlines)
        let data = Data((trimmed.isEmpty ? "{}" : trimmed).utf8)
        let decoded: JSONValue
        do {
            decoded = try JSONDecoder().decode(JSONValue.self, from: data)
        } catch {
            throw InferenceError.invalidToolArguments(tool: name, raw: rawArguments, detail: error.localizedDescription)
        }
        guard case .object(let dict) = decoded else {
            throw InferenceError.invalidToolArguments(tool: name, raw: rawArguments, detail: "tool arguments must be a JSON object")
        }
        return ToolCall(id: id, name: name, rawArguments: rawArguments, arguments: ToolArguments(dict))
    }

    /// Lenient parser used by streaming inference: captures malformed JSON in `parseError`
    /// so the agent loop can return a structured tool error and let the model retry cleanly.
    public static func parseCapturingError(id: String, name: String, rawArguments: String) -> ToolCall {
        do {
            return try parse(id: id, name: name, rawArguments: rawArguments)
        } catch {
            return ToolCall(
                id: id,
                name: name,
                rawArguments: rawArguments,
                arguments: ToolArguments([:]),
                parseError: "\(error)"
            )
        }
    }
}

/// What the model thought before a reply. It goes back with the conversation, so that the model knows why it did what
/// it did. Claude signs its thinking, and checks the signature; other models leave `signature` empty.
public enum ThinkingBlock: Equatable, Sendable {
    case thinking(text: String, signature: String)
    case redacted(data: String)

    public var isSigned: Bool {
        if case .thinking(_, let signature) = self { return !signature.isEmpty }
        return true
    }
}

public enum ChatMessage: Equatable, Sendable {
    case system(String)
    case user([ContentPart])
    case assistant(content: String?, toolCalls: [ToolCall], thinkingBlocks: [ThinkingBlock] = [])
    case tool(callID: String, name: String, content: String)

    public static func userText(_ text: String) -> ChatMessage {
        .user([.text(text)])
    }
}

/// OpenAI function tool schema definition. Encoded deterministically with sorted keys so Zone 0
/// never drifts byte-for-byte across turns.
public struct ToolDefinition: Equatable, Sendable {
    public var name: String
    public var description: String
    public var parameters: JSONValue

    public init(name: String, description: String, parameters: JSONValue) {
        self.name = name
        self.description = description
        self.parameters = parameters
    }

    public func toJSONValue() -> JSONValue {
        .object([
            "type": .string("function"),
            "function": .object([
                "name": .string(name),
                "description": .string(description),
                "parameters": parameters,
            ]),
        ])
    }
}

// MARK: - Options, Usage & Responses

public struct ChatRequestOptions: Equatable, Sendable {
    public var model: String
    /// Always explicitly sent as `chat_template_kwargs.enable_thinking`.
    public var enableThinking: Bool
    /// The most to write. `nil` leaves that to the model.
    public var maxTokens: Int?
    public var temperature: Double?
    /// How long the server may send nothing at all before it counts as gone. A reply can take any time it needs.
    public var silenceLimitSeconds: TimeInterval

    public init(
        model: String = Ctrl.defaultModelID,
        enableThinking: Bool = false,
        maxTokens: Int? = nil,
        temperature: Double? = nil,
        silenceLimitSeconds: TimeInterval = 120
    ) {
        self.model = model
        self.enableThinking = enableThinking
        self.maxTokens = maxTokens
        self.temperature = temperature
        self.silenceLimitSeconds = silenceLimitSeconds
    }
}

public struct TokenUsage: Equatable, Sendable, Codable {
    public var promptTokens: Int
    public var completionTokens: Int
    public var totalTokens: Int
    public var cachedTokens: Int

    public init(promptTokens: Int = 0, completionTokens: Int = 0, totalTokens: Int = 0, cachedTokens: Int = 0) {
        self.promptTokens = promptTokens
        self.completionTokens = completionTokens
        self.totalTokens = totalTokens
        self.cachedTokens = cachedTokens
    }

    public var cacheHitRatio: Double {
        guard promptTokens > 0 else { return 0 }
        return Double(cachedTokens) / Double(promptTokens)
    }
}

public struct ChatResponse: Equatable, Sendable {
    public var content: String
    public var reasoning: String
    public var thinkingBlocks: [ThinkingBlock]
    public var toolCalls: [ToolCall]
    public var finishReason: String?
    public var usage: TokenUsage
    public var ttftMs: Double?
    public var totalMs: Double

    public init(
        content: String,
        reasoning: String = "",
        thinkingBlocks: [ThinkingBlock] = [],
        toolCalls: [ToolCall] = [],
        finishReason: String? = nil,
        usage: TokenUsage = TokenUsage(),
        ttftMs: Double? = nil,
        totalMs: Double = 0
    ) {
        self.content = content
        self.reasoning = reasoning
        self.thinkingBlocks = thinkingBlocks
        self.toolCalls = toolCalls
        self.finishReason = finishReason
        self.usage = usage
        self.ttftMs = ttftMs
        self.totalMs = totalMs
    }
}

/// Shared protocol for HTTP inference clients (`OpenAIClient`, `AnthropicClient`).
public protocol InferenceClient: Sendable {
    func listModels(timeoutSeconds: TimeInterval) async throws -> [ModelInfo]
    func streamChat(
        messages: [ChatMessage],
        tools: [ToolDefinition],
        options: ChatRequestOptions
    ) -> AsyncThrowingStream<ChatStreamEvent, Error>
    func chat(
        messages: [ChatMessage],
        tools: [ToolDefinition],
        options: ChatRequestOptions
    ) async throws -> ChatResponse
}

public extension InferenceClient {
    func listModels() async throws -> [ModelInfo] {
        try await listModels(timeoutSeconds: 10)
    }

    func chat(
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
}

public enum ChatStreamEvent: Equatable, Sendable {
    case textDelta(String)
    case reasoningDelta(String)
    case completed(ChatResponse)
}

public enum InferenceError: Error, LocalizedError, Equatable, CustomStringConvertible, Sendable {
    case invalidURL(String)
    case missingModel
    case httpStatus(Int, String)
    case serverError(String)
    /// The connection closed before the reply was complete.
    case truncatedStream(String)
    case invalidResponse(String)
    case invalidToolArguments(tool: String, raw: String, detail: String)
    case transport(String)
    /// The model or its provider declined to answer. The reply is incomplete, including any tool calls in it.
    case refused(String)

    public var errorDescription: String? { description }

    public var description: String {
        switch self {
        case .invalidURL(let s): return "invalid inference URL: \(s)"
        case .missingModel: return "no model configured — select or enter a model ID in Settings → Server (or pass --model)"
        case .httpStatus(let code, let body): return "HTTP \(code): \(body.prefix(300))"
        case .serverError(let detail): return "inference engine error: \(detail)"
        case .truncatedStream(let detail): return "the model's reply was cut off: \(detail)"
        case .invalidResponse(let detail): return "invalid server response: \(detail)"
        case .invalidToolArguments(let tool, let raw, let detail):
            return "invalid JSON arguments for tool '\(tool)' (\(detail)): \(raw.prefix(200))"
        case .transport(let detail): return "inference transport error: \(detail)"
        case .refused(let reason): return "the model declined this request: \(reason)"
        }
    }

    /// Whether asking again can work. The other errors come from the request or the settings, and would come back.
    public var mayPass: Bool {
        switch self {
        case .truncatedStream, .invalidResponse, .serverError, .transport: return true
        case .httpStatus(let code, _): return [408, 409, 425, 429].contains(code) || code >= 500
        case .invalidURL, .missingModel, .invalidToolArguments, .refused: return false
        }
    }

    /// Whether the conversation has outgrown what the model can read. Claude also refuses many pictures at once if some are very large, which
    /// its error calls "many-image requests".
    public var isTooLong: Bool {
        guard case .httpStatus(let code, let body) = self, code == 400 || code == 413 else { return false }
        let text = body.lowercased()
        return code == 413 || text.contains("context") || text.contains("too long") || text.contains("too large") || text.contains("many-image")
    }
}
