import AVFoundation
import CtrlAudio
import CtrlCore
import Foundation
import Speech
import Testing

/// Answers every request from `handler` without touching the network.
private final class StubURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: ((URLRequest) -> (HTTPURLResponse, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        let (response, data) = handler(request)
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@Suite("CtrlAudio")
struct CtrlAudioTests {
    @Test("PCMChunker and AudioPreRollBuffer preserve boundaries cleanly")
    func audioBuffers() {
        var chunker = PCMChunker(chunkMs: 20, sampleRate: 24_000) // 480 samples per chunk = 960 bytes
        let samples = [Int16](repeating: 1000, count: 1000)
        let chunks = chunker.push(samples)
        #expect(chunks.count == 2)
        #expect(chunks[0].count == 960)
        let tail = chunker.flush()
        #expect(tail?.count == 80) // 40 remaining samples * 2 bytes

        var preRoll = AudioPreRollBuffer(maxChunks: 2)
        preRoll.append(Data([1]))
        preRoll.append(Data([2]))
        preRoll.append(Data([3]))
        #expect(preRoll.drain() == [Data([2]), Data([3])])
        #expect(preRoll.drain().isEmpty)
    }

    @Test("ReadyChime is a click-free 200 ms WAV whose second note is higher than its first")
    func readyChimeWaveform() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("ready-chime-\(UUID().uuidString).wav")
        try ReadyChime.wavData.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let file = try AVAudioFile(forReading: url)
        #expect(file.fileFormat.sampleRate == 24_000)
        #expect(file.fileFormat.channelCount == 1)
        #expect(file.length == 4_800)

        let buf = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 4_800))
        try file.read(into: buf)
        let x = Array(UnsafeBufferPointer(start: try #require(buf.floatChannelData)[0], count: 4_800))

        let peak = x.map(abs).max() ?? 0
        #expect(peak > 0.2 && peak < 0.3)
        #expect(abs(x[0]) < 0.001)
        #expect(abs(x[4_799]) < 0.001)

        // Upward zero crossings per second approximate pitch.
        func pitch(_ range: Range<Int>) -> Double {
            let rises = range.dropFirst().filter { x[$0 - 1] < 0 && x[$0] >= 0 }.count
            return Double(rises) / (Double(range.count) / 24_000)
        }
        #expect(abs(pitch(120..<1_440) - 1_175) < 60)
        #expect(abs(pitch(2_400..<4_300) - 1_760) < 60)
    }

    @Test("SpeechSpeaker tracks pending synthesis as speaking and reports synthesis failures instead of dropping text (#4, #11)")
    @MainActor
    func speechSpeakerTracksPendingAndReportsFailure() async {
        let speaker = SpeechSpeaker()
        var failedTexts: [String] = []
        speaker.onSpeechFailed = { text, _ in
            failedTexts.append(text)
        }

        var cfg = CtrlConfig()
        cfg.ttsBackend = .openAICompatible
        // Port 1 on loopback fails immediately with ECONNREFUSED
        cfg.ttsServerURL = URL(string: "http://127.0.0.1:1/v1")!

        speaker.speakSentence("Fallback visible reply.", config: cfg)
        // #11: Immediately reported as speaking/pending while request is queued/in-flight
        #expect(speaker.isSpeaking)
        #expect(speaker.hasPendingSpeech)

        // Wait briefly for the immediate connection-refused failure to surface
        for _ in 0..<40 {
            if !speaker.hasPendingSpeech { break }
            try? await Task.sleep(nanoseconds: 25_000_000)
        }

        // #4: Failure surfaced to caller so speak-only replies are never silently lost!
        #expect(failedTexts == ["Fallback visible reply."])
        #expect(!speaker.isSpeaking)
        #expect(!speaker.hasPendingSpeech)

        // Cancelling immediately suppresses failure callbacks for the cancelled generation
        failedTexts.removeAll()
        speaker.speakSentence("Cancelled sentence.", config: cfg)
        #expect(speaker.hasPendingSpeech)
        speaker.stop()
        #expect(!speaker.isSpeaking)
        #expect(!speaker.hasPendingSpeech)
        try? await Task.sleep(nanoseconds: 100_000_000)
        #expect(failedTexts.isEmpty)
    }

    @Test("SpeechSpeaker plays an in-process engine's sentences in order and reports the one that fails")
    @MainActor
    func speechSpeakerUsesInProcessEngine() async {
        struct FakeEngine: SpeechEngine {
            struct Failure: Error {}
            func prepare() async throws {}
            func unload() async {}
            func synthesize(_ text: String, config: CtrlConfig) async throws -> Data {
                if text == "Broken." { throw Failure() }
                return Data(text.utf8)
            }
        }
        let speaker = SpeechSpeaker(engines: [.paradee: FakeEngine()])
        var played: [String] = []
        var failed: [String] = []
        speaker.playIntegratedWAV = { data, rate, onFinished in
            played.append("\(String(decoding: data, as: UTF8.self)) \(rate)")
            onFinished()
            return true
        }
        speaker.onSpeechFailed = { text, _ in failed.append(text) }

        var cfg = CtrlConfig()
        cfg.ttsBackend = .paradee
        cfg.ttsRate = 1.5
        speaker.prepareBackend(for: cfg)
        for sentence in ["One.", "Broken.", "Two."] { speaker.speakSentence(sentence, config: cfg) }
        #expect(speaker.hasPendingSpeech)
        for _ in 0..<80 where speaker.hasPendingSpeech { try? await Task.sleep(for: .milliseconds(25)) }

        #expect(played == ["One. 1.5", "Two. 1.5"])
        #expect(failed == ["Broken."])
        #expect(!speaker.isSpeaking)
        #expect(speaker.backendStatus == "Ready")

        let withoutEngine = SpeechSpeaker()
        withoutEngine.onSpeechFailed = { text, _ in failed.append(text) }
        withoutEngine.speakSentence("Nobody can say this.", config: cfg)
        for _ in 0..<80 where withoutEngine.hasPendingSpeech { try? await Task.sleep(for: .milliseconds(25)) }
        #expect(failed.last == "Nobody can say this.")
    }

    private struct SlowEngine: SpeechEngine {
        func prepare() async throws {}
        func unload() async {}
        func synthesize(_ text: String, config: CtrlConfig) async throws -> Data {
            // Like the real voice, keeps going when its caller is cancelled.
            await Task.detached { try? await Task.sleep(for: .milliseconds(80)) }.value
            return Data(text.utf8)
        }
    }

    @Test("A sentence spoken straight after a stop stays pending until it plays, and the stopped one never does")
    @MainActor
    func speechSpeakerRestartsAfterStop() async {
        let speaker = SpeechSpeaker(engines: [.paradee: SlowEngine()])
        var played: [String] = []
        speaker.playIntegratedWAV = { data, _, _ in
            played.append(String(decoding: data, as: UTF8.self))
            return true
        }
        speaker.speakSentence("Old.", config: CtrlConfig())
        try? await Task.sleep(for: .milliseconds(30))
        speaker.stop()
        speaker.speakSentence("New.", config: CtrlConfig())
        for _ in 0..<200 where played.isEmpty {
            #expect(speaker.isSpeaking && speaker.hasPendingSpeech)
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(played == ["New."])
    }

    @Test("A device change that cuts off one sentence moves on to the next, and a lone emoji is skipped")
    @MainActor
    func speechSpeakerSurvivesDeviceChange() async {
        let speaker = SpeechSpeaker(engines: [.paradee: SlowEngine()])
        var played: [String] = []
        var failed: [String] = []
        speaker.playIntegratedWAV = { data, _, _ in
            played.append(String(decoding: data, as: UTF8.self))
            return true
        }
        speaker.onSpeechFailed = { text, _ in failed.append(text) }
        for sentence in ["One.", "🎉", "Two."] { speaker.speakSentence(sentence, config: CtrlConfig()) }
        try? await Task.sleep(for: .milliseconds(400))
        #expect(played == ["One."])

        speaker.integratedPlaybackInterrupted()
        #expect(played == ["One.", "Two."])
        speaker.integratedPlaybackInterrupted()
        #expect(!speaker.isSpeaking)
        speaker.integratedPlaybackInterrupted()
        #expect(played.count == 2)
        #expect(failed.isEmpty)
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

    @Test("OpenAISTTClient attaches Bearer Authorization header when configured")
    func openAISTTClientBearerAuth() async throws {
        var capturedAuth: String?
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [StubURLProtocol.self]
        StubURLProtocol.handler = { req in
            capturedAuth = req.value(forHTTPHeaderField: "Authorization")
            let http = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
            return (http, Data("{\"text\":\"hello world\"}".utf8))
        }

        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("ctrl-stt-test-\(UUID().uuidString).wav")
        try WAVEncoder.encodePCM16Mono(Data(repeating: 0, count: 320), sampleRate: 24_000).write(to: tmp)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let client = OpenAISTTClient(
            baseURL: URL(string: "https://api.openai.com/v1")!,
            apiKey: "sk-stt-key",
            model: "whisper-1",
            sessionConfiguration: cfg
        )
        let res = try await client.transcribe(audioFileURL: tmp, hotwords: ["ctrl"])
        #expect(res.transcript == "hello world")
        #expect(capturedAuth == "Bearer sk-stt-key")
    }
}
