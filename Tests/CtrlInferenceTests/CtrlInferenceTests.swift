import CtrlCore
@testable import CtrlInference
import Foundation
import Testing
import os

/// Deterministic URLProtocol stub for testing `SfnxClient` without touching the network.
final class MockURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?
    nonisolated(unsafe) static var failureAfterData: URLError?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let (resp, data) = try handler(request)
            client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
            // Deliver in small slices to exercise incremental SSE chunk boundaries
            let step = 37
            var offset = 0
            while offset < data.count {
                let end = min(offset + step, data.count)
                client?.urlProtocol(self, didLoad: data[offset..<end])
                offset = end
            }
            if let failure = Self.failureAfterData {
                client?.urlProtocol(self, didFailWithError: failure)
            } else {
                client?.urlProtocolDidFinishLoading(self)
            }
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

private extension InputStream {
    func readAll() -> Data {
        open()
        defer { close() }
        var all = Data(), buffer = [UInt8](repeating: 0, count: 4096)
        while case let count = read(&buffer, maxLength: buffer.count), count > 0 { all.append(contentsOf: buffer[..<count]) }
        return all
    }
}

@Suite("CtrlInference", .serialized)
struct CtrlInferenceTests {
    @Test("SSEParser reassembles split chunks and detects [DONE]")
    func sseParserChunking() {
        var parser = SSEParser()
        let p1 = parser.feed(Data("data: {\"a\":".utf8))
        #expect(p1.isEmpty)
        let p2 = parser.feed(Data("1}\n\n: keepalive\n\ndata: [DONE]\n\n".utf8))
        #expect(p2 == [.data("{\"a\":1}"), .done])
    }

    @Test("encodeChatBody is byte-identical regardless of tool registration order and always sends enable_thinking")
    func canonicalPrefixInvariance() throws {
        let tA = ToolDefinition(name: "ax_press", description: "Press", parameters: ["type": "object"])
        let tB = ToolDefinition(name: "open_app", description: "Open", parameters: ["type": "object"])
        let msgs: [ChatMessage] = [.system("You are ctrl."), .userText("hi")]
        let opts = ChatRequestOptions(model: "qwen4-35b-a3b", enableThinking: false)

        let body1 = try SfnxClient.encodeChatBody(messages: msgs, tools: [tA, tB], options: opts, stream: true)
        let body2 = try SfnxClient.encodeChatBody(messages: msgs, tools: [tB, tA], options: opts, stream: true)
        #expect(body1 == body2)

        let decoded = try JSONDecoder().decode(JSONValue.self, from: body1)
        let root = try #require(decoded.objectValue)
        #expect(root["chat_template_kwargs"] == .object(["enable_thinking": .bool(false)]))
        #expect(root["stream_options"] == .object(["include_usage": .bool(true)]))
        #expect(root["temperature"] == nil)
    }

    @Test("SfnxClient streams tool calls, coerces stringified booleans, and parses cached_tokens")
    func mockStreamChatAndCoercion() async throws {
        let sse = """
        data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_1","function":{"name":"ax_set_value","arguments":"{\\"table_id\\":\\"e1\\","}}]}}]}

        data: {"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"\\"element_id\\":4,\\"text\\":\\"hello\\",\\"submit\\":\\"True\\"}"}}]},"finish_reason":"tool_calls"}]}

        data: {"choices":[],"usage":{"prompt_tokens":2461,"completion_tokens":52,"total_tokens":2513,"prompt_tokens_details":{"cached_tokens":2377}}}

        data: [DONE]

        """

        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [MockURLProtocol.self]
        cfg.connectionProxyDictionary = [:]

        MockURLProtocol.handler = { req in
            let http = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [
                "Content-Type": "text/event-stream",
            ])!
            return (http, Data(sse.utf8))
        }

        let client = SfnxClient(baseURL: URL(string: "http://127.0.0.1:8080/v1")!, sessionConfiguration: cfg)
        let resp = try await client.chat(
            messages: [.system("sys"), .userText("search hello")],
            options: ChatRequestOptions(model: "test-model")
        )

        #expect(resp.finishReason == "tool_calls")
        #expect(resp.usage.promptTokens == 2461)
        #expect(resp.usage.cachedTokens == 2377)
        #expect(resp.usage.cacheHitRatio > 0.96)
        #expect(resp.toolCalls.count == 1)
        let call = try #require(resp.toolCalls.first)
        #expect(call.name == "ax_set_value")
        #expect(try call.arguments.requireString("table_id") == "e1")
        #expect(try call.arguments.requireInt("element_id") == 4)
        #expect(try call.arguments.requireBool("submit") == true)
    }

    @Test("What the model thought goes back to it, under its server's own name for it", arguments: ["reasoning_content", "reasoning"], ThinkingParameterStyle.allCases)
    func reasoningGoesBack(field: String, style: ThinkingParameterStyle) async throws {
        let sse = """
        data: {"choices":[{"delta":{"\(field)":"The reviews "}}]}

        data: {"choices":[{"delta":{"\(field)":"are in /tmp."}}]}

        data: {"choices":[{"delta":{"content":"Five."},"finish_reason":"stop"}]}

        data: [DONE]

        """
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [MockURLProtocol.self]
        let sent = OSAllocatedUnfairLock(initialState: [Data]())
        MockURLProtocol.handler = { req in
            let body = try #require(req.httpBodyStream).readAll()
            sent.withLock { $0.append(body) }
            return (HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!, Data(sse.utf8))
        }
        let client = OpenAIClient(
            baseURL: try #require(URL(string: "http://127.0.0.1:8080/v1")), thinkingParameterStyle: style, sessionConfiguration: cfg
        )
        let options = ChatRequestOptions(model: "test-model")
        let resp = try await client.chat(messages: [.userText("How many?")], options: options)
        #expect(resp.thinkingBlocks == [.thinking(text: "The reviews are in /tmp.", signature: "")])

        let next: [ChatMessage] = [.userText("How many?"), .assistant(content: resp.content, toolCalls: [], thinkingBlocks: resp.thinkingBlocks)]
        _ = try await client.chat(messages: next, options: options)
        let body = try #require(try JSONDecoder().decode(JSONValue.self, from: sent.withLock { $0[1] }).objectValue)
        #expect(body["messages"]?.arrayValue?.last == .object([
            "role": .string("assistant"), "content": .string("Five."), field: .string("The reviews are in /tmp."),
        ]))
    }

    @Test("Claude is not sent reasoning it didn't sign")
    func unsignedReasoningStaysHere() throws {
        let body = try AnthropicClient.encodeMessagesBody(
            messages: [.userText("How many?"), .assistant(content: "Five.", toolCalls: [], thinkingBlocks: [.thinking(text: "In /tmp.", signature: "")])],
            tools: [], options: ChatRequestOptions(model: "claude-opus-5-6"), stream: true
        )
        #expect(!String(decoding: body, as: UTF8.self).contains("In /tmp."))
    }

    @Test("Claude may write as much as the model can, which its server is asked once")
    func claudeOutputLimit() async throws {
        let sse = """
        data: {"type":"content_block_start","index":0,"content_block":{"type":"text","text":"Hi."}}

        data: {"type":"message_delta","delta":{"stop_reason":"end_turn"}}

        data: {"type":"message_stop"}

        """
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [MockURLProtocol.self]
        let asked = OSAllocatedUnfairLock(initialState: [String]())
        MockURLProtocol.handler = { req in
            let path = try #require(req.url?.path())
            asked.withLock { $0.append(path) }
            let body = path.hasSuffix("/messages") ? sse : #"{"id":"claude-opus-5-6","max_input_tokens":1000000,"max_tokens":128000}"#
            return (HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!, Data(body.utf8))
        }
        let client = AnthropicClient(baseURL: try #require(URL(string: "http://127.0.0.1:8080/v1")), sessionConfiguration: cfg)
        for _ in 1...2 { _ = try await client.chat(messages: [.userText("Hi")], options: ChatRequestOptions(model: "claude-opus-5-6")) }
        #expect(asked.withLock { $0 } == ["/v1/models/claude-opus-5-6", "/v1/messages", "/v1/messages"])

        let model = try JSONDecoder().decode(ModelInfo.self, from: Data(#"{"id":"claude-opus-5-6","max_input_tokens":1000000,"max_tokens":128000}"#.utf8))
        #expect(model.nCtx == 1_000_000)
        #expect(model.maxOutput == 128_000)
    }

    @Test("SfnxClient decodes live sfnx nested /v1/models schema")
    func decodeSfnxModels() async throws {
        let payload = """
        {"object":"list","data":[{"id":"qwen4-35b-a3b","object":"model","status":{"value":"loaded"},"meta":{"n_ctx":262144,"thinking_off":true},"architecture":{"input_modalities":["text","image"],"output_modalities":["text"]}}]}
        """
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [MockURLProtocol.self]
        MockURLProtocol.handler = { req in
            let http = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
            return (http, Data(payload.utf8))
        }
        let client = SfnxClient(baseURL: URL(string: "http://127.0.0.1:8080/v1")!, sessionConfiguration: cfg)
        let models = try await client.listModels()
        #expect(models.count == 1)
        let m = try #require(models.first)
        #expect(m.id == "qwen4-35b-a3b")
        #expect(m.status == "loaded")
        #expect(m.nCtx == 262144)
        #expect(m.thinkingOff == true)
        #expect(m.supportsVision == true)
        #expect(m.outputModalities == ["text"])
    }

    @Test("SfnxClient surfaces HTTP errors loudly")
    func mockHTTPError() async {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [MockURLProtocol.self]
        MockURLProtocol.handler = { req in
            let http = HTTPURLResponse(url: req.url!, statusCode: 503, httpVersion: "HTTP/1.1", headerFields: nil)!
            return (http, Data("backend busy".utf8))
        }

        let client = SfnxClient(baseURL: URL(string: "http://127.0.0.1:8080/v1")!, sessionConfiguration: cfg)
        await #expect(throws: InferenceError.httpStatus(503, "backend busy")) {
            _ = try await client.listModels()
        }
    }

    @Test("SfnxClient surfaces mid-stream engine errors and premature stream truncation loudly")
    func streamEngineErrorAndTruncation() async {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [MockURLProtocol.self]

        // 1. Mid-stream error object
        MockURLProtocol.handler = { req in
            let http = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "text/event-stream"])!
            let sse = "data: {\"error\":{\"message\":\"KV cache OOM\"}}\n\n"
            return (http, Data(sse.utf8))
        }
        let client = SfnxClient(baseURL: URL(string: "http://127.0.0.1:8080/v1")!, sessionConfiguration: cfg)
        await #expect(throws: InferenceError.serverError("KV cache OOM")) {
            _ = try await client.chat(messages: [.userText("hi")], options: ChatRequestOptions(model: "test-model"))
        }

        // 2. Truncated stream (EOF without [DONE] or finish_reason)
        MockURLProtocol.handler = { req in
            let http = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "text/event-stream"])!
            let sse = "data: {\"choices\":[{\"delta\":{\"content\":\"The total is $4\"}}]}\n\n"
            return (http, Data(sse.utf8))
        }
        do {
            _ = try await client.chat(messages: [.userText("what is the total?")], options: ChatRequestOptions(model: "test-model"))
            Issue.record("Expected truncatedStream error")
        } catch InferenceError.truncatedStream {
            // expected
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
    }

    @Test("SfnxClient captures malformed tool JSON in ToolCall.parseError instead of crashing stream")
    func malformedToolJSONCaptured() async throws {
        let sse = """
        data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_bad","function":{"name":"open_app","arguments":"{\\"app\\":\\"Ghostty"}}]},"finish_reason":"tool_calls"}]}

        data: [DONE]

        """
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [MockURLProtocol.self]
        MockURLProtocol.handler = { req in
            let http = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "text/event-stream"])!
            return (http, Data(sse.utf8))
        }
        let client = SfnxClient(baseURL: URL(string: "http://127.0.0.1:8080/v1")!, sessionConfiguration: cfg)
        let resp = try await client.chat(messages: [.userText("open ghostty")], options: ChatRequestOptions(model: "test-model"))
        #expect(resp.toolCalls.count == 1)
        #expect(resp.toolCalls[0].parseError != nil)
    }

    @Test("OpenAIClient sends Bearer Authorization header on /models and /chat/completions when apiKey is set")
    func openAIClientBearerAuth() async throws {
        var seenHeaders: [String?] = []
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [MockURLProtocol.self]

        MockURLProtocol.handler = { req in
            seenHeaders.append(req.value(forHTTPHeaderField: "Authorization"))
            if req.url?.path.hasSuffix("/models") == true {
                let http = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
                return (http, Data("{\"object\":\"list\",\"data\":[{\"id\":\"gpt-4o\"}]}".utf8))
            }
            let http = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [
                "Content-Type": "text/event-stream",
            ])!
            let sse = "data: {\"choices\":[{\"delta\":{\"reasoning\":\"plan\",\"content\":\"ok\"},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n"
            return (http, Data(sse.utf8))
        }

        let authed = OpenAIClient(
            baseURL: URL(string: "https://api.openai.com/v1")!,
            apiKey: "  sk-test-secret \n",
            sessionConfiguration: cfg
        )
        let models = try await authed.listModels()
        #expect(models.map(\.id) == ["gpt-4o"])
        let resp = try await authed.chat(messages: [.userText("hi")], options: ChatRequestOptions(model: "gpt-4o"))
        #expect(resp.content == "ok")
        #expect(resp.reasoning == "plan")
        #expect(seenHeaders == ["Bearer sk-test-secret", "Bearer sk-test-secret"])

        seenHeaders.removeAll()
        let unauthed = OpenAIClient(
            baseURL: URL(string: "http://localhost:8080/v1")!,
            apiKey: "   ",
            sessionConfiguration: cfg
        )
        _ = try await unauthed.listModels()
        _ = try await unauthed.chat(messages: [.userText("hi")], options: ChatRequestOptions(model: "local-model"))
        #expect(seenHeaders == [nil, nil])
    }

    @Test("OpenAIClient omits chat_template_kwargs on remote/standard endpoints and fails loudly on empty model")
    func thinkingParameterStyleAndMissingModel() async throws {
        // Missing model fails loudly before hitting the network
        #expect(throws: InferenceError.missingModel) {
            _ = try OpenAIClient.encodeChatBody(
                messages: [.userText("hi")],
                tools: [],
                options: ChatRequestOptions(model: "   "),
                stream: true
            )
        }

        // Standard OpenAI encoding omits chat_template_kwargs
        let standardBody = try OpenAIClient.encodeChatBody(
            messages: [.userText("hi")],
            tools: [],
            options: ChatRequestOptions(model: "gpt-4o", enableThinking: true),
            stream: true,
            includeChatTemplateKwargs: false
        )
        let standardJSON = try JSONDecoder().decode(JSONValue.self, from: standardBody)
        #expect(standardJSON.objectValue?["chat_template_kwargs"] == nil)

        // Remote URL with `.auto` omits chat_template_kwargs on the wire
        var capturedBody: Data?
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [MockURLProtocol.self]
        MockURLProtocol.handler = { req in
            if let stream = req.httpBodyStream {
                stream.open()
                defer { stream.close() }
                var buf = Data()
                var chunk = [UInt8](repeating: 0, count: 4096)
                while stream.hasBytesAvailable {
                    let n = stream.read(&chunk, maxLength: chunk.count)
                    if n <= 0 { break }
                    buf.append(chunk, count: n)
                }
                capturedBody = buf
            } else {
                capturedBody = req.httpBody
            }
            let http = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [
                "Content-Type": "text/event-stream",
            ])!
            return (http, Data("data: {\"choices\":[{\"delta\":{\"content\":\"hi\"},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n".utf8))
        }

        let remoteClient = OpenAIClient(
            baseURL: URL(string: "https://api.openai.com/v1")!,
            apiKey: "sk-remote",
            thinkingParameterStyle: .auto,
            sessionConfiguration: cfg
        )
        _ = try await remoteClient.chat(messages: [.userText("hello")], options: ChatRequestOptions(model: "gpt-4o", enableThinking: true))
        let remotePayload = try #require(capturedBody)
        let remoteJSON = try JSONDecoder().decode(JSONValue.self, from: remotePayload)
        #expect(remoteJSON.objectValue?["chat_template_kwargs"] == nil)

        // Session configuration clears proxy dictionary only for local/LAN hosts
        let localCfg = OpenAIClient.makeSessionConfiguration(for: URL(string: "http://127.0.0.1:8080/v1")!)
        #expect(localCfg.connectionProxyDictionary != nil)
        #expect(localCfg.connectionProxyDictionary?.isEmpty == true)

        let cloudCfg = OpenAIClient.makeSessionConfiguration(for: URL(string: "https://api.openai.com/v1")!)
        #expect(cloudCfg.connectionProxyDictionary == nil)
    }

    @Test("AnthropicClient encodes system, sorted tools, coalesced user/tool/image turns, cache_control, and signed thinking blocks")
    func anthropicRequestEncoding() throws {
        #expect(throws: InferenceError.missingModel) {
            _ = try AnthropicClient.encodeMessagesBody(
                messages: [.userText("hi")],
                tools: [],
                options: ChatRequestOptions(model: ""),
                stream: true
            )
        }

        let toolCall = try ToolCall.parse(id: "toolu_1", name: "look_at_screen", rawArguments: "{\"scope\":\"window\"}")
        let messages: [ChatMessage] = [
            .system("You are ctrl."),
            .userText("What is on my screen?"),
            .assistant(
                content: nil,
                toolCalls: [toolCall],
                thinkingBlocks: [.thinking(text: "Need a screenshot.", signature: "sig_abc")]
            ),
            .tool(callID: "toolu_1", name: "look_at_screen", content: "{\"ok\":true}"),
            .user([.text("Captured shot s1"), .imageJPEG(Data([0xFF, 0xD8, 0xFF]))]),
        ]
        let tB = ToolDefinition(name: "open_app", description: "Open", parameters: ["type": "object"])
        let tA = ToolDefinition(name: "ax_press", description: "Press", parameters: ["type": "object"])

        // Modern Claude models (4.6+, 5.x+) use adaptive thinking with sufficient max_tokens
        let body = try AnthropicClient.encodeMessagesBody(
            messages: messages,
            tools: [tB, tA],
            options: ChatRequestOptions(model: "claude-sonnet-5-6", enableThinking: true, maxTokens: 96, temperature: 0.2),
            stream: true
        )
        let root = try #require(try JSONDecoder().decode(JSONValue.self, from: body).objectValue)
        #expect(root["model"] == .string("claude-sonnet-5-6"))
        #expect(root["temperature"] == nil) // omitted when thinking is enabled
        let thinking = try #require(root["thinking"]?.objectValue)
        #expect(thinking["type"] == .string("adaptive"))
        #expect(thinking["budget_tokens"] == nil)
        let maxTokens = try #require(root["max_tokens"]?.coercedInt)
        #expect(maxTokens == AnthropicClient.thinkingMaxTokensFloor)

        // Legacy Claude models (3.7 / 4.0 / 4.1 / 4.5) still use enabled + budget_tokens with max_tokens > budget_tokens
        let legacyBody = try AnthropicClient.encodeMessagesBody(
            messages: messages,
            tools: [tB, tA],
            options: ChatRequestOptions(model: "claude-sonnet-4-5-20250929", enableThinking: true, maxTokens: 96, temperature: 0.2),
            stream: true
        )
        let legacyRoot = try #require(try JSONDecoder().decode(JSONValue.self, from: legacyBody).objectValue)
        let legacyThinking = try #require(legacyRoot["thinking"]?.objectValue)
        #expect(legacyThinking["type"] == .string("enabled"))
        let legacyBudget = try #require(legacyThinking["budget_tokens"]?.coercedInt)
        let legacyMaxTokens = try #require(legacyRoot["max_tokens"]?.coercedInt)
        #expect(legacyBudget >= AnthropicClient.minThinkingBudgetTokens)
        #expect(legacyMaxTokens > legacyBudget)

        // System extracted with ephemeral cache_control
        let sysBlocks = try #require(root["system"]?.arrayValue)
        #expect(sysBlocks.count == 1)
        #expect(sysBlocks[0].objectValue?["text"] == .string("You are ctrl."))
        #expect(sysBlocks[0].objectValue?["cache_control"] == .object(["type": .string("ephemeral")]))

        // Tools sorted with input_schema and cache_control on last tool
        let encodedTools = try #require(root["tools"]?.arrayValue)
        #expect(encodedTools.count == 2)
        #expect(encodedTools[0].objectValue?["name"] == .string("ax_press"))
        #expect(encodedTools[0].objectValue?["input_schema"] == .object(["type": .string("object")]))
        #expect(encodedTools[1].objectValue?["name"] == .string("open_app"))
        #expect(encodedTools[1].objectValue?["cache_control"] == .object(["type": .string("ephemeral")]))

        // Consecutive tool_result + user multimodal observation coalesced into one user turn
        let encodedMsgs = try #require(root["messages"]?.arrayValue)
        #expect(encodedMsgs.count == 3) // user, assistant, coalesced user(tool_result + text + image)
        #expect(encodedMsgs[0].objectValue?["role"] == .string("user"))
        #expect(encodedMsgs[1].objectValue?["role"] == .string("assistant"))
        #expect(encodedMsgs[2].objectValue?["role"] == .string("user"))

        // Assistant turn preserves signed thinking block before tool_use
        let assistantBlocks = try #require(encodedMsgs[1].objectValue?["content"]?.arrayValue)
        #expect(assistantBlocks.count == 2)
        #expect(assistantBlocks[0].objectValue?["type"] == .string("thinking"))
        #expect(assistantBlocks[0].objectValue?["signature"] == .string("sig_abc"))
        #expect(assistantBlocks[1].objectValue?["type"] == .string("tool_use"))
        #expect(assistantBlocks[1].objectValue?["input"] == .object(["scope": .string("window")]))

        // Coalesced final user turn contains tool_result + text + base64 JPEG image with cache_control
        let finalUserBlocks = try #require(encodedMsgs[2].objectValue?["content"]?.arrayValue)
        #expect(finalUserBlocks.count == 3)
        #expect(finalUserBlocks[0].objectValue?["type"] == .string("tool_result"))
        #expect(finalUserBlocks[1].objectValue?["type"] == .string("text"))
        #expect(finalUserBlocks[2].objectValue?["type"] == .string("image"))
        #expect(finalUserBlocks[2].objectValue?["cache_control"] == .object(["type": .string("ephemeral")]))
    }

    @Test("AnthropicClient authenticates with x-api-key, decodes /models, and streams thinking + tool_use + cache telemetry")
    func anthropicStreamingAndModels() async throws {
        var seenAPIKeys: [String?] = []
        var seenVersions: [String?] = []
        var seenAuthHeaders: [String?] = []

        let sse = """
        event: message_start
        data: {"type":"message_start","message":{"id":"msg_1","usage":{"input_tokens":120,"cache_creation_input_tokens":80,"cache_read_input_tokens":1800,"output_tokens":1}}}

        event: content_block_start
        data: {"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":""}}

        event: content_block_delta
        data: {"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"Check frontmost app."}}

        event: content_block_delta
        data: {"type":"content_block_delta","index":0,"delta":{"type":"signature_delta","signature":"sig_xyz_123"}}

        event: content_block_stop
        data: {"type":"content_block_stop","index":0}

        event: content_block_start
        data: {"type":"content_block_start","index":1,"content_block":{"type":"tool_use","id":"toolu_01","name":"open_app","input":{}}}

        event: content_block_delta
        data: {"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":"{\\"app\\":\\"Safari\\"}"}}

        event: content_block_stop
        data: {"type":"content_block_stop","index":1}

        event: message_delta
        data: {"type":"message_delta","delta":{"stop_reason":"tool_use"},"usage":{"output_tokens":42}}

        event: message_stop
        data: {"type":"message_stop"}

        """

        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [MockURLProtocol.self]
        MockURLProtocol.handler = { req in
            seenAPIKeys.append(req.value(forHTTPHeaderField: "x-api-key"))
            seenVersions.append(req.value(forHTTPHeaderField: "anthropic-version"))
            seenAuthHeaders.append(req.value(forHTTPHeaderField: "Authorization"))
            if req.url?.path.hasSuffix("/models") == true {
                #expect(req.url?.query() == "limit=1000")
                let http = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
                return (http, Data("{\"data\":[{\"id\":\"claude-sonnet-4-6\",\"display_name\":\"Claude Sonnet 4.6\"}]}".utf8))
            }
            let http = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [
                "Content-Type": "text/event-stream",
            ])!
            return (http, Data(sse.utf8))
        }

        let client = AnthropicClient(
            baseURL: URL(string: "https://api.anthropic.com/v1")!,
            apiKey: "sk-ant-test-key",
            sessionConfiguration: cfg
        )
        let models = try await client.listModels()
        #expect(models.map(\.id) == ["claude-sonnet-4-6"])

        let resp = try await client.chat(
            messages: [.system("sys"), .userText("open safari")],
            options: ChatRequestOptions(model: "claude-sonnet-4-6", enableThinking: true, maxTokens: 64)
        )
        #expect(seenAPIKeys == ["sk-ant-test-key", "sk-ant-test-key"])
        #expect(seenVersions == [AnthropicClient.apiVersion, AnthropicClient.apiVersion])
        #expect(seenAuthHeaders == [nil, nil])
        #expect(resp.finishReason == "tool_calls")
        #expect(resp.reasoning == "Check frontmost app.")
        #expect(resp.thinkingBlocks == [.thinking(text: "Check frontmost app.", signature: "sig_xyz_123")])
        #expect(resp.usage.promptTokens == 2000)
        #expect(resp.usage.cachedTokens == 1800)
        #expect(resp.usage.completionTokens == 42)
        #expect(resp.toolCalls.count == 1)
        #expect(resp.toolCalls[0].id == "toolu_01")
        #expect(resp.toolCalls[0].name == "open_app")
        #expect(try resp.toolCalls[0].arguments.requireString("app") == "Safari")

        // Verify max_tokens stop_reason normalizes to "length" and mid-stream error surfaces loudly
        MockURLProtocol.handler = { req in
            let http = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [
                "Content-Type": "text/event-stream",
            ])!
            let maxTokSSE = """
            data: {"type":"content_block_start","index":0,"content_block":{"type":"text","text":"partial"}}

            data: {"type":"message_delta","delta":{"stop_reason":"max_tokens"},"usage":{"output_tokens":10}}

            data: {"type":"message_stop"}

            """
            return (http, Data(maxTokSSE.utf8))
        }
        let truncResp = try await client.chat(
            messages: [.userText("hi")],
            options: ChatRequestOptions(model: "claude-sonnet-4-6")
        )
        #expect(truncResp.finishReason == "length")
        #expect(truncResp.content == "partial")

        MockURLProtocol.handler = { req in
            let http = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [
                "Content-Type": "text/event-stream",
            ])!
            return (http, Data("data: {\"type\":\"error\",\"error\":{\"type\":\"overloaded_error\",\"message\":\"Overloaded\"}}\n\n".utf8))
        }
        await #expect(throws: InferenceError.serverError("Overloaded")) {
            _ = try await client.chat(messages: [.userText("hi")], options: ChatRequestOptions(model: "claude-sonnet-4-6"))
        }
    }

    @Test("Claude 5 and later get low effort and room to think when thinking is off", arguments: [
        ("claude-opus-5-6", true), ("claude-sonnet-5", true), ("claude-haiku-5-5", true), ("claude-fable-5-2", true),
        ("claude-mythos-preview", true), ("claude-opus-4-8", false), ("claude-sonnet-4-20250514", false),
        ("claude-haiku-4-5", false), ("claude-3-7-sonnet-latest", false), ("qwen3-32b", false),
    ])
    func claudeThinkingOff(model: String, thinksByDefault: Bool) throws {
        #expect(AnthropicClient.thinksByDefault(model: model) == thinksByDefault)
        let body = try AnthropicClient.encodeMessagesBody(
            messages: [.userText("hi")],
            tools: [],
            options: ChatRequestOptions(model: model, maxTokens: 32),
            stream: true
        )
        let root = try #require(try JSONDecoder().decode(JSONValue.self, from: body).objectValue)
        #expect(root["thinking"] == nil)
        #expect(root["output_config"] == (thinksByDefault ? .object(["effort": .string("low")]) : nil))
        #expect(root["max_tokens"]?.coercedInt == (thinksByDefault ? AnthropicClient.thinkingMaxTokensFloor : 32))
    }

    private func reply(from sse: String, anthropic: Bool) async throws -> ChatResponse {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [MockURLProtocol.self]
        MockURLProtocol.handler = { req in
            let http = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [
                "Content-Type": "text/event-stream",
            ])!
            return (http, Data(sse.utf8))
        }
        let url = URL(string: "https://cloud.example.com/v1")!
        let client: any InferenceClient = anthropic
            ? AnthropicClient(baseURL: url, apiKey: "key", sessionConfiguration: cfg)
            : OpenAIClient(baseURL: url, apiKey: "key", sessionConfiguration: cfg)
        return try await client.chat(messages: [.userText("hi")], tools: [], options: ChatRequestOptions(model: "m", maxTokens: 64))
    }

    @Test("A declined reply throws with its reason, even when it holds a complete tool call")
    func refusals() async throws {
        let toolCall = """
        data: {"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"t1","name":"open_app","input":{}}}

        data: {"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":"{\\"app\\":\\"Mail\\"}"}}


        """
        let stopped = "data: {\"type\":\"message_stop\"}\n\n"
        for (details, reason) in [
            ("{\"type\":\"refusal\",\"category\":\"cyber\",\"explanation\":\"Not allowed.\"}", "Not allowed."),
            ("{\"type\":\"refusal\",\"category\":\"cyber\",\"explanation\":null}", "cyber"),
            ("null", "no reason given"),
        ] {
            let refusal = "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"refusal\",\"stop_details\":\(details)}}\n\n"
            await #expect(throws: InferenceError.refused(reason)) {
                _ = try await reply(from: toolCall + refusal + stopped, anthropic: true)
            }
        }
        await #expect(throws: InferenceError.refused("the provider's content filter stopped the reply")) {
            let filtered = "data: {\"choices\":[{\"delta\":{\"content\":\"par\"},\"finish_reason\":\"content_filter\"}]}\n\ndata: [DONE]\n\n"
            _ = try await reply(from: filtered, anthropic: false)
        }
        let full = "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"model_context_window_exceeded\"}}\n\n"
        #expect(try await reply(from: full + stopped, anthropic: true).finishReason == "length")
    }

    @Test("A garbled reply is reported, not skipped", arguments: [true, false])
    func garbledReply(anthropic: Bool) async throws {
        let error = await #expect(throws: InferenceError.self) {
            _ = try await reply(from: "data: {not json}\n\n", anthropic: anthropic)
        }
        #expect(error?.description.contains("malformed") == true)
    }

    @Test("A connection that drops in the middle of a line is a cut-off reply, not a garbled one", arguments: [true, false], [true, false])
    func cutOffReply(anthropic: Bool, withError: Bool) async throws {
        let whole = anthropic
            ? "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"Test drive\"}}\n\n"
            : "data: {\"choices\":[{\"delta\":{\"content\":\"Test drive\"}}]}\n\n"
        MockURLProtocol.failureAfterData = withError ? URLError(.networkConnectionLost) : nil
        defer { MockURLProtocol.failureAfterData = nil }
        do {
            _ = try await reply(from: whole + whole.prefix(50), anthropic: anthropic)
            Issue.record("Expected truncatedStream error")
        } catch InferenceError.truncatedStream {
            // expected
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
    }

    @Test("A finished reply stands even when the connection drops in the line after it")
    func cutOffAfterFinish() async throws {
        let done = "data: {\"choices\":[{\"delta\":{\"content\":\"Done.\"},\"finish_reason\":\"stop\"}]}\n\ndata: [DO"
        #expect(try await reply(from: done, anthropic: false).content == "Done.")
    }

    @Test("OpenAI gets its own token limit field, and reasoning off only where tools need it", arguments: [
        ("gpt-6-luna", true, "none"), ("gpt-4.1", true, nil), ("o4-mini", true, nil), ("gpt-6-luna", false, nil),
    ])
    func openAIRequestFields(model: String, isOpenAI: Bool, effort: String?) throws {
        let body = try OpenAIClient.encodeChatBody(
            messages: [.userText("hi")],
            tools: [ToolDefinition(name: "open_app", description: "Open", parameters: ["type": "object"])],
            options: ChatRequestOptions(model: model, maxTokens: 64),
            stream: true,
            includeChatTemplateKwargs: false,
            isOpenAI: isOpenAI
        )
        let root = try #require(try JSONDecoder().decode(JSONValue.self, from: body).objectValue)
        #expect(root["max_completion_tokens"]?.coercedInt == (isOpenAI ? 64 : nil))
        #expect(root["max_tokens"]?.coercedInt == (isOpenAI ? nil : 64))
        #expect(root["reasoning_effort"] == effort.map(JSONValue.string))
    }

    @Test("Gemini's parallel calls stay separate without an index, and its signature goes back with the call")
    func geminiToolCalls() async throws {
        let sse = """
        data: {"choices":[{"delta":{"tool_calls":[{"id":"a","type":"function","function":{"name":"open_app","arguments":"{\\"app\\":\\"Mail\\"}"},"extra_content":{"google":{"thought_signature":"sig"}}}]}}]}

        data: {"choices":[{"delta":{"tool_calls":[{"id":"b","type":"function","function":{"name":"open_app","arguments":"{\\"app\\":\\"Notes\\"}"}}]},"finish_reason":"tool_calls"}]}

        data: [DONE]


        """
        let calls = try await reply(from: sse, anthropic: false).toolCalls
        #expect(calls.map(\.id) == ["a", "b"])
        #expect(try calls.map { try $0.arguments.requireString("app") } == ["Mail", "Notes"])

        let body = try OpenAIClient.encodeChatBody(
            messages: [.assistant(content: nil, toolCalls: calls)],
            tools: [],
            options: ChatRequestOptions(model: "gemini-3-flash"),
            stream: true
        )
        let root = try #require(try JSONDecoder().decode(JSONValue.self, from: body).objectValue)
        let sent = try #require(root["messages"]?.arrayValue?.first?.objectValue?["tool_calls"]?.arrayValue)
        #expect(sent[0].objectValue?["extra_content"] == .object(["google": .object(["thought_signature": .string("sig")])]))
        #expect(sent[1].objectValue?["extra_content"] == nil)
    }

    @Test("Making room also helps when Claude refuses many large pictures at once, but not with other refused requests", arguments: [
        (400, "messages.3.content.0.image: a picture exceeds the limit for many-image requests (3000 pixels)", true),
        (400, "prompt is too long: 210000 tokens > 200000 maximum", true),
        (400, "tools.0.name: String should match pattern", false),
        (401, "many-image requests", false),
    ])
    func refusedForItsLength(code: Int, body: String, tooLong: Bool) {
        #expect(InferenceError.httpStatus(code, body).isTooLong == tooLong)
    }

    /// A server that keeps pictures, as sfnx does, or only looks as if it did.
    private final class PictureServer: @unchecked Sendable {
        enum Kind { case keepsPictures, hasNoFiles, ignoresIDs, hasNoFilesAndIgnoresIDs, isFull }
        private let lock = NSLock()
        private var kept: [String: Data] = [:]
        private var log: [(path: String, whole: Int, named: Int)] = []
        private var kind: Kind
        private var failures: [Int] = []
        private var garbled = false

        init(_ kind: Kind) { self.kind = kind }

        var uploads: Int { lock.withLock { log.count { $0.path == "POST files" } } }
        /// The pictures in each request for an answer: how many were sent whole, and how many by id.
        var asked: [[Int]] { lock.withLock { log.filter { $0.path == "POST completions" }.map { [$0.whole, $0.named] } } }
        func forgetEverything(then kind: Kind = .keepsPictures) { lock.withLock { kept = [:]; self.kind = kind; log = [] } }
        func failOnce(with status: Int) { lock.withLock { failures.append(status) } }
        func garbleNextList() { lock.withLock { garbled = true } }

        func client(url: String = "http://127.0.0.1:8080/v1") -> OpenAIClient {
            let cfg = URLSessionConfiguration.ephemeral
            cfg.protocolClasses = [MockURLProtocol.self]
            MockURLProtocol.handler = { [self] in try answer($0) }
            return OpenAIClient(baseURL: URL(string: url)!, sessionConfiguration: cfg)
        }

        private func answer(_ req: URLRequest) throws -> (HTTPURLResponse, Data) {
            let body = req.httpBodyStream?.readAll() ?? req.httpBody ?? Data()
            return try lock.withLock {
                let path = "\(req.httpMethod ?? "GET") \(req.url!.lastPathComponent)"
                func reply(_ status: Int, _ text: String) -> (HTTPURLResponse, Data) {
                    (HTTPURLResponse(url: req.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!, Data(text.utf8))
                }
                if path.hasSuffix("files") {
                    if [.hasNoFiles, .hasNoFilesAndIgnoresIDs].contains(kind) { return reply(404, #"{"error":{"message":"not found"}}"#) }
                    if path.hasPrefix("GET"), garbled { garbled = false; throw URLError(.cannotParseResponse) }
                    if path.hasPrefix("GET") { return reply(200, #"{"object":"list","data":[]}"#) }
                    log.append((path, 0, 0))
                    if kind == .isFull { return reply(400, #"{"error":{"message":"full","param":"file","code":"storage_limit_exceeded"}}"#) }
                    #expect(req.value(forHTTPHeaderField: "Content-Type")?.hasPrefix("multipart/form-data; boundary=") == true)
                    let start = try #require(body.range(of: Data("image/jpeg\r\n\r\n".utf8))).upperBound
                    let end = try #require(body.range(of: Data("\r\n--".utf8), options: .backwards)).lowerBound
                    #expect(body.range(of: Data("name=\"purpose\"\r\n\r\nvision\r\n".utf8)) != nil)
                    let id = "file-\(log.count)-\(kept.count)"
                    kept[id] = Data(body[start..<end])
                    return reply(200, #"{"id":"\#(id)","bytes":\#(end - start)}"#)
                }
                let root = try #require(try JSONDecoder().decode(JSONValue.self, from: body).objectValue)
                let parts = root["messages"]?.arrayValue?.flatMap { $0.objectValue?["content"]?.arrayValue ?? [] }.compactMap(\.objectValue) ?? []
                let ids = parts.compactMap { $0["file"]?.objectValue?["file_id"]?.stringValue }
                if root["max_tokens"]?.coercedInt != 1 { log.append((path, parts.count { $0["image_url"] != nil }, ids.count)) }
                if !failures.isEmpty { return reply(failures.removeFirst(), "busy") }
                if ![.ignoresIDs, .hasNoFilesAndIgnoresIDs].contains(kind), let gone = ids.first(where: { kept[$0] == nil }) {
                    return reply(400, #"{"error":{"message":"no uploaded file \#(gone)","param":"messages[0].content[0].file.file_id","code":"\#(kind == .hasNoFiles ? "unsupported_parameter" : "file_not_found")"}}"#)
                }
                return reply(200, "data: {\"choices\":[{\"delta\":{\"content\":\"ok\"},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n")
            }
        }
    }

    private func pictures(_ names: String...) -> [ChatMessage] {
        names.map { .user([.text("The screen"), .imageJPEG(Data([0xFF, 0xD8, 0x0D, 0x0A] + $0.utf8))]) }
    }

    private let toServer = ChatRequestOptions(model: "m")

    @Test("A server that keeps pictures gets each one once, and its id from then on")
    func picturesGoOnce() async throws {
        let server = PictureServer(.keepsPictures), client = server.client()
        _ = try await client.chat(messages: [.userText("hi")], options: toServer)
        #expect(server.asked == [[0, 0]])
        _ = try await client.chat(messages: pictures("a", "b", "a"), options: toServer)
        _ = try await client.chat(messages: pictures("a", "b", "a", "c"), options: toServer)
        #expect(server.uploads == 3)
        #expect(server.asked == [[0, 0], [0, 3], [0, 4]])
    }

    @Test("Pictures the server has deleted are sent again, and go along whole if it stopped keeping any")
    func deletedPictures() async throws {
        let server = PictureServer(.keepsPictures), client = server.client()
        _ = try await client.chat(messages: pictures("a", "b"), options: toServer)
        server.forgetEverything()
        #expect(try await client.chat(messages: pictures("a", "b", "c"), options: toServer).content == "ok")
        #expect(server.asked == [[0, 3], [0, 3]])
        #expect(server.uploads == 4)

        server.forgetEverything(then: .hasNoFiles)
        #expect(try await client.chat(messages: pictures("a", "b", "c"), options: toServer).content == "ok")
        #expect(server.asked == [[0, 3], [3, 0]])
    }

    @Test("A garbled answer to whether the server keeps pictures changes nothing")
    func garbledCheck() async throws {
        let server = PictureServer(.keepsPictures), client = server.client()
        for _ in 0..<2 {
            _ = try await client.chat(messages: pictures("a"), options: toServer)
            client.keptPictures.withLock { $0.answer?.at = .distantPast }
            server.garbleNextList()
        }
        #expect(server.asked == [[0, 1], [0, 1]])
        #expect(server.uploads == 1)
    }

    @Test("Pictures go along whole once an older server runs there, which would leave out those it gets by id")
    func olderServer() async throws {
        let server = PictureServer(.keepsPictures), client = server.client()
        _ = try await client.chat(messages: pictures("a"), options: toServer)
        server.forgetEverything(then: .hasNoFilesAndIgnoresIDs)
        client.keptPictures.withLock { $0.answer?.at = .distantPast }
        _ = try await client.chat(messages: pictures("a"), options: toServer)
        #expect(server.asked == [[1, 0]])
    }

    @Test("Pictures go along whole to a server that keeps none, would leave them out, has no room, or isn't the user's own", arguments: [
        ("http://127.0.0.1:8080/v1", PictureServer.Kind.hasNoFiles, 0),
        ("http://127.0.0.1:8080/v1", .ignoresIDs, 0),
        ("http://127.0.0.1:8080/v1", .isFull, 2),
        ("https://cloud.example.com/v1", .keepsPictures, 0),
    ])
    private func wholePictures(url: String, kind: PictureServer.Kind, uploads: Int) async throws {
        let server = PictureServer(kind), client = server.client(url: url)
        for _ in 0..<2 { _ = try await client.chat(messages: pictures("a", "b"), options: toServer) }
        #expect(server.asked == [[2, 0], [2, 0]])
        #expect(server.uploads == uploads)
    }

    @Test("After the server failed on named pictures, the next try sends them again")
    func serverFailedOnPictures() async throws {
        let server = PictureServer(.keepsPictures), client = server.client()
        _ = try await client.chat(messages: pictures("a"), options: toServer)
        server.failOnce(with: 503)
        await #expect(throws: InferenceError.httpStatus(503, "busy")) {
            _ = try await client.chat(messages: pictures("a"), options: toServer)
        }
        _ = try await client.chat(messages: pictures("a"), options: toServer)
        #expect(server.uploads == 2)
        #expect(server.asked == [[0, 1], [0, 1], [0, 1]])
    }
}
