import CtrlCore
import CtrlInference
import Foundation
import Testing

/// Deterministic URLProtocol stub for testing `SfnxClient` without touching the network.
final class MockURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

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
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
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
        #expect(root["temperature"]?.coercedDouble == 0.0)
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
        let resp = try await client.chat(messages: [.system("sys"), .userText("search hello")])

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
            _ = try await client.chat(messages: [.userText("hi")])
        }

        // 2. Truncated stream (EOF without [DONE] or finish_reason)
        MockURLProtocol.handler = { req in
            let http = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "text/event-stream"])!
            let sse = "data: {\"choices\":[{\"delta\":{\"content\":\"The total is $4\"}}]}\n\n"
            return (http, Data(sse.utf8))
        }
        do {
            _ = try await client.chat(messages: [.userText("what is the total?")])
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
        let resp = try await client.chat(messages: [.userText("open ghostty")])
        #expect(resp.toolCalls.count == 1)
        #expect(resp.toolCalls[0].parseError != nil)
    }

    @Test("AppleDictationSTT deduplicates and caps contextualStrings at 95 terms")
    func hotwordBudgetCap() {
        let input = (1...120).map { "Term\($0)" } + ["term1", "  ", "Term2"]
        let ctx = AppleDictationSTT.makeAnalysisContext(hotwords: input)
        let list = ctx.contextualStrings[.general] ?? []
        #expect(list.count == AppleDictationSTT.maxContextualTerms)
        #expect(list.first == "Term1")
    }

    @Test("WAVEncoder emits valid 44-byte RIFF WAVE header around PCM16 data")
    func wavHeaderValidity() {
        let pcm = Data(repeating: 0x11, count: 960)
        let wav = WAVEncoder.encodePCM16Mono(pcm, sampleRate: 24_000)
        #expect(wav.count == 44 + 960)
        #expect(String(decoding: wav.prefix(4), as: UTF8.self) == "RIFF")
        #expect(String(decoding: wav[8..<12], as: UTF8.self) == "WAVE")
        #expect(String(decoding: wav[36..<40], as: UTF8.self) == "data")
    }
}
