import CtrlCore
import CtrlLink
import Foundation
import Testing

@testable import CtrlHost

@Suite("While no client is connected")
@MainActor
struct ClientAwayTests {
    @Test("A running task carries on, and its answer is there when a client is back")
    func answerIsKept() async throws {
        let lab = try HostLab { $0.ttsEnabled = true }
        lab.model.reply(speak: "Spoken.", print: "Printed.")
        lab.model.held = true
        lab.type("work")
        await eventually("the task to start") { lab.state.isTurnRunning }
        lab.host.detach()
        lab.model.held = false
        await lab.settle()
        #expect(lab.answers.isEmpty)

        lab.reattach()
        #expect(lab.answers.map(\.printText) == ["Printed."])
        #expect(lab.answers.map(\.speakText) == ["Spoken."])
        #expect(lab.answers.allSatisfy { $0.speech == nil }, "nothing is left to say it with")
        #expect(lab.voice.said.isEmpty)

        lab.host.detach()
        lab.reattach()
        #expect(lab.answers.isEmpty, "each answer is delivered once")
    }

    @Test("What the connection lost comes back first, in order, and without speech")
    func undelivered() async throws {
        let lab = try HostLab()
        let lost = Notice(title: "Lost", text: "a", speech: [SpokenLine(id: 1, text: "a")])
        lab.host.detach(undelivered: [.notice(lost), .flash(StatusFlash("gone", seconds: 1))])
        lab.host.announce("Later", "b")
        lab.reattach()
        #expect(lab.notices.map(\.title) == ["Lost", "Later"])
        #expect(lab.notices.map(\.id).first == lost.id)
        #expect(lab.notices.allSatisfy { $0.speech == nil })
        #expect(lab.flashes.isEmpty)
    }

    @Test("Only the latest news is kept")
    func limit() async throws {
        let lab = try HostLab()
        lab.host.detach()
        for number in 1...25 { lab.host.announce("\(number)", "x") }
        lab.reattach()
        #expect(lab.notices.map(\.title) == (6...25).map(String.init))
    }

    @Test("Losing the client while ctrl is talking does not leave it talking for ever")
    func speechEnds() async throws {
        let lab = try HostLab { $0.ttsEnabled = true }
        lab.playsSpeech = false
        lab.model.reply(speak: "First. Second.", print: "")
        lab.type("one")
        await eventually("the first answer") { lab.answers.count == 1 }
        lab.type("two")
        #expect(!lab.state.queuedPreview.isEmpty, "it waits until ctrl is done talking")

        lab.host.detach()
        await lab.settle()
        lab.reattach()
        #expect(lab.answered == ["two"])
    }

    @Test("Losing the client while the user is talking does not hold requests back for ever")
    func talkingEnds() async throws {
        let lab = try HostLab()
        lab.model.held = true
        lab.type("one")
        await eventually("the task to start") { lab.state.isTurnRunning }
        lab.send(.capturingVoice(true))
        lab.host.detach()
        #expect(!lab.host.userIsTalking)
        lab.model.held = false
        await lab.settle()
    }
}
