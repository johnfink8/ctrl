import CtrlAudio
import CtrlCore
import CtrlLink
import Foundation
import Testing

@Suite("Playing speech")
@MainActor
struct SpeechPlayerTests {
    private let player = SpeechPlayer()
    private let log = Log()

    private final class Log {
        var played: [String] = []
        var failed: [String] = []
        var ended: [String] = []
        var speaking: [Bool] = []
        var finishClip: (() -> Void)?
        var progress = 0.0
    }

    init() {
        player.playIntegratedWAV = { [log] wav, rate, onFinished in
            log.played.append("\(String(decoding: wav, as: UTF8.self)) \(rate)")
            log.finishClip = onFinished
            return true
        }
        player.onSpeechFailed = { [log] text, _ in log.failed.append(text) }
        player.integratedPlaybackProgress = { [log] in log.progress }
        player.onEnded = { [log] id, heard, userSpoke in
            log.ended.append(heard == Double(id) ? "\(id) heard" : "\(id) cut off after \(heard.formatted())\(userSpoke ? " by speaking" : "")")
        }
        player.onSpeakingStateChanged = { [log] in log.speaking.append($0) }
    }

    private func lines(_ ids: ClosedRange<Int>) -> [SpokenLine] {
        ids.map { SpokenLine(id: $0, text: "Sentence \($0).") }
    }

    private func clip(_ id: Int) -> SpeechAudio { .clip(wav: Data("Sentence \(id).".utf8), rate: 1.5) }

    private func finishClip() async {
        let finish = log.finishClip
        log.finishClip = nil
        finish?()
        await Task.yield()
        try? await Task.sleep(for: .milliseconds(5))
    }

    @Test("ctrl counts as speaking from the announcement until the last sentence has been heard, in order")
    func playsInOrder() async {
        player.expect(lines(1...2))
        #expect(player.isSpeaking && player.hasPendingSpeech)
        #expect(log.played.isEmpty)
        player.receive(clip(1), for: 1)
        player.receive(clip(2), for: 2)
        #expect(log.played == ["Sentence 1. 1.5"])
        await finishClip()
        #expect(log.played == ["Sentence 1. 1.5", "Sentence 2. 1.5"])
        #expect(player.isSpeaking && log.ended.isEmpty)
        await finishClip()
        #expect(!player.isSpeaking)
        #expect(log.ended == ["2 heard"])
        #expect(log.speaking == [true, false])
        #expect(player.isWithinEchoGuard(cooldownSeconds: 5))
    }

    @Test("A sentence that could not be made is reported, and the rest still play")
    func failedSentence() async {
        player.expect(lines(1...2))
        player.receive(.failed("no voice"), for: 1)
        #expect(log.failed == ["Sentence 1."])
        #expect(player.isSpeaking)
        player.receive(clip(2), for: 2)
        await finishClip()
        #expect(log.ended == ["2 heard"])

        player.expect(lines(3...3))
        player.receive(.failed("no voice"), for: 3)
        #expect(!player.isSpeaking)
        #expect(log.ended == ["2 heard", "3 heard"])
    }

    @Test("Stopping is silent at once, covers audio still on its way, and is reported once")
    func stopping() async {
        player.expect(lines(1...3))
        player.receive(clip(1), for: 1)
        player.stop()
        player.stop()
        #expect(!player.isSpeaking && !player.hasPendingSpeech)
        #expect(log.ended == ["3 cut off after 0"])
        await finishClip()
        player.receive(clip(2), for: 2)
        player.receive(clip(3), for: 3)
        #expect(log.played == ["Sentence 1. 1.5"])

        player.expect(lines(4...4))
        player.receive(clip(4), for: 4)
        #expect(log.played.last == "Sentence 4. 1.5")
    }

    @Test("Sentences can be refused before they were ever announced here")
    func refusing() {
        player.stop(through: 4)
        #expect(log.ended == ["4 cut off after 0"])
        player.receive(clip(4), for: 4)
        #expect(log.played.isEmpty && !player.isSpeaking)
        player.stop(through: 4)
        #expect(log.ended.count == 1)
    }

    @Test("A reply that arrives while the microphone hears something waits, and plays if it was only a noise")
    func heldFromTheStart() async {
        player.hold()
        player.expect(lines(1...2))
        player.receive(clip(1), for: 1)
        #expect(!player.isSpeaking && player.hasPendingSpeech)
        #expect(log.played.isEmpty && log.speaking.isEmpty)
        player.release()
        #expect(player.isSpeaking)
        player.receive(clip(2), for: 2)
        await finishClip()
        await finishClip()
        #expect(log.played == ["Sentence 1. 1.5", "Sentence 2. 1.5"])
        #expect(log.ended == ["2 heard"])
    }

    @Test("A noise only interrupts a sentence, which then starts over")
    func noise() async {
        player.expect(lines(1...2))
        player.receive(clip(1), for: 1)
        player.receive(clip(2), for: 2)
        await finishClip()
        let old = log.finishClip
        player.hold(skipEchoCooldown: true)
        #expect(!player.isSpeaking && !player.isWithinEchoGuard())
        #expect(log.ended.isEmpty)
        player.release()
        #expect(log.played == ["Sentence 1. 1.5", "Sentence 2. 1.5", "Sentence 2. 1.5"])
        old?()
        await Task.yield()
        try? await Task.sleep(for: .milliseconds(5))
        #expect(player.isSpeaking, "the end of the cut-off playback is not the end of the new one")
        await finishClip()
        #expect(log.ended == ["2 heard"])
        #expect(log.speaking == [true, false, true, false])
    }

    @Test("Once the user has said something, all that is left to say is dropped and handed back to be read")
    func interruption() async {
        let replies = ["heard", "cut off", "never begun"].map { SpokenReply(id: UUID(), prompt: "question", text: $0) }
        player.expect(lines(1...1), of: replies[0])
        player.expect(lines(2...3), of: replies[1])
        player.receive(clip(1), for: 1)
        player.receive(clip(2), for: 2)
        await finishClip()
        log.progress = 0.4
        player.hold()
        player.expect(lines(4...4), of: replies[2])
        #expect(player.stop(userSpoke: true) == Array(replies[1...]))
        #expect(log.ended == ["4 cut off after 1.4 by speaking"])
        player.receive(clip(3), for: 3)
        player.receive(clip(4), for: 4)
        player.release()
        #expect(log.played == ["Sentence 1. 1.5", "Sentence 2. 1.5"])
        #expect(!player.isSpeaking && !player.hasPendingSpeech)

        player.expect(lines(5...5))
        player.receive(clip(5), for: 5)
        #expect(log.played.last == "Sentence 5. 1.5")
    }

    @Test("A sentence that started over after a noise counts for as much as was heard of it at most")
    func heardBeforeANoise() {
        player.expect(lines(1...1))
        player.receive(clip(1), for: 1)
        log.progress = 0.6
        player.hold()
        player.release()
        log.progress = 0.1
        player.hold()
        player.stop(userSpoke: true)
        #expect(log.ended == ["1 cut off after 0.6 by speaking"])
    }

    @Test("Stopping while held leaves nothing to say afterwards")
    func stopWhileHeld() {
        player.expect(lines(1...2))
        player.receive(clip(1), for: 1)
        player.hold()
        player.stop()
        player.release()
        #expect(!player.isSpeaking && !player.hasPendingSpeech)
        #expect(log.played.count == 1)
        #expect(log.ended == ["2 cut off after 0"])
    }

    @Test("A device change that cuts off one sentence moves on to the next")
    func deviceChange() {
        player.expect(lines(1...2))
        player.receive(clip(1), for: 1)
        player.receive(clip(2), for: 2)
        player.integratedPlaybackInterrupted()
        #expect(log.played.count == 2)
        player.integratedPlaybackInterrupted()
        #expect(!player.isSpeaking)
        player.integratedPlaybackInterrupted()
        #expect(log.played.count == 2)
        #expect(log.ended == ["2 heard"])
    }

    @Test("Audio that cannot be played shows the sentence instead")
    func unplayableAudio() {
        player.playIntegratedWAV = nil
        player.expect(lines(1...1))
        player.receive(.clip(wav: Data("not audio".utf8), rate: 1), for: 1)
        #expect(log.failed == ["Sentence 1."])
        #expect(!player.isSpeaking)
        #expect(log.ended == ["1 heard"])
    }
}
