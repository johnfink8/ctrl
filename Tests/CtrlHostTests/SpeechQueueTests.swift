import CtrlCore
import CtrlLink
import Foundation
import Testing

@testable import CtrlHost

@Suite("Making speech")
@MainActor
struct SpeechQueueTests {
    private let voice = FakeVoice()
    private let queue: SpeechQueue
    private let log = Log()

    private final class Log {
        var sent: [HostMessage] = []
        var idle = 0
        var unheard: [UnheardSpeech] = []
        var status: String?
        var clips: [String] {
            sent.compactMap {
                if case .speechAudio(let id, .clip(let wav, let rate)) = $0 {
                    "\(id) \(String(decoding: wav, as: UTF8.self)) \(rate)"
                } else {
                    nil
                }
            }
        }
    }

    init() {
        queue = SpeechQueue(engines: [.paradee: voice])
        queue.send = { [log] in log.sent.append($0) }
        queue.onIdle = { [log] in log.idle += 1 }
        queue.onUnheard = { [log] in log.unheard.append($0) }
        queue.onStatus = { [log] in log.status = $0 }
    }

    private func config(_ backend: TTSBackendChoice = .paradee, rate: Double = 1.5) -> HostSettings {
        var config = HostSettings()
        config.ttsBackend = backend
        config.ttsRate = rate
        return config
    }

    @Test("Sentences come out in order at the chosen speed, and one that fails is reported in its place")
    func inOrder() async {
        let lines = queue.add(["One.", "Broken.", " Two. "], config: config())
        #expect(lines == [SpokenLine(id: 1, text: "One."), SpokenLine(id: 2, text: "Broken."), SpokenLine(id: 3, text: "Two.")])
        #expect(queue.isActive)
        await eventually("all three") { log.sent.count == 3 }
        #expect(log.clips == ["1 One. 1.5", "3 Two. 1.5"])
        guard case .speechAudio(id: 2, .failed(let reason)) = log.sent[1] else {
            Issue.record("sentence 2 should have failed, got \(log.sent[1])")
            return
        }
        #expect(reason.hasPrefix("Paradee (Built In): "))
        #expect(log.status == "Ready")

        // Made is not heard: ctrl is still talking until the client says otherwise.
        #expect(queue.isActive)
        queue.ended(through: 2, heard: 2)
        #expect(queue.isActive && log.idle == 0)
        queue.ended(through: 3, heard: 3)
        #expect(!queue.isActive && log.idle == 1)
        #expect(log.unheard.isEmpty)
    }

    @Test("An interruption drops what the client knew about and keeps what was added since")
    func interruption() async {
        voice.held = true
        queue.add(["One.", "Two.", "Three."], config: config())
        await eventually("the first sentence to start") { voice.said == ["One."] }
        queue.add(["New."], config: config())
        queue.ended(through: 3, heard: 1.5, userSpoke: true)
        #expect(queue.isActive && log.idle == 0)
        #expect(log.unheard == [
            UnheardSpeech(text: "One. Two. Three.", isAnnouncement: false, lastSentence: 3, heard: 6.0 / 14, userSpoke: true),
        ], "all of the first sentence and half of the second, by their length")
        voice.held = false
        await eventually("the new sentence") { !log.sent.isEmpty }
        try? await Task.sleep(for: .milliseconds(30))
        #expect(log.clips == ["4 New. 1.5"])
        #expect(voice.said == ["One.", "New."])
    }

    @Test("When the core stops talking by itself it tells the client, and waits to hear that it is quiet")
    func stopFromTheCore() async {
        queue.stop()
        #expect(log.sent.isEmpty)
        voice.held = true
        queue.add(["One.", "Two."], config: config())
        await eventually("the first sentence to start") { voice.said == ["One."] }
        queue.stop()
        #expect(log.sent == [.stopSpeaking(through: 2)])
        #expect(queue.isActive)
        queue.ended(through: 2, heard: 0)
        #expect(!queue.isActive && log.idle == 1)
        #expect(log.unheard.map(\.heard) == [0] && log.unheard.map(\.userSpoke) == [false])
        voice.held = false
        try? await Task.sleep(for: .milliseconds(30))
        #expect(log.clips.isEmpty)
    }

    @Test("What was heard is counted for each reply by itself")
    func severalReplies() {
        queue.add(["Heard."], config: config())
        queue.add(["Partly."], config: config())
        queue.add(["The build is done."], config: config(), isAnnouncement: true)
        queue.ended(through: 3, heard: 1.25, userSpoke: true)
        #expect(log.unheard.map(\.text) == ["Partly.", "The build is done."])
        #expect(log.unheard.map(\.heard) == [0.25, 0])
        #expect(log.unheard.map(\.isAnnouncement) == [false, true])
        #expect(!queue.isActive && log.idle == 1)
    }

    @Test("A lone emoji is not a sentence, the macOS voice is left to the client, and speeds stay within what Paradee can do")
    func whatCanBeSaid() async {
        #expect(queue.add(["🎉", "  "], config: config()).isEmpty)
        #expect(!queue.isActive)
        queue.add(["Hello."], config: config(.appleSystem))
        await eventually("the first message") { log.sent.count == 1 }
        #expect(log.sent == [.speechAudio(id: 1, .deviceVoice)])
        queue.add(["Fast."], config: config(rate: 3))
        await eventually("the clip") { log.sent.count == 2 }
        #expect(log.clips == ["2 Fast. 1.65"])
    }

    @Test("A speech server that cannot be reached is reported, not skipped")
    func unreachableServer() async {
        var config = config(.openAICompatible)
        config.ttsServerURL = URL(string: "http://127.0.0.1:1/v1")
        queue.add(["Hello."], config: config)
        await eventually("the failure") { log.sent.count == 1 }
        guard case .speechAudio(id: 1, .failed(let reason)) = log.sent[0] else {
            Issue.record("expected a failure, got \(log.sent[0])")
            return
        }
        #expect(reason.hasPrefix("Server TTS request error"))
    }

    @Test("A voice that is not there fails instead of staying silent")
    func missingVoice() async {
        let queue = SpeechQueue(engines: [:])
        var sent: [HostMessage] = []
        queue.send = { sent.append($0) }
        queue.add(["Hello."], config: config())
        await eventually("the failure") { sent.count == 1 }
        #expect(sent == [.speechAudio(id: 1, .failed("No voice engine for Paradee (Built In)"))])
    }
}
