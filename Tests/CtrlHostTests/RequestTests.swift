import CtrlCore
import CtrlLink
import CtrlSystem
import Foundation
import Testing

@testable import CtrlHost

@Suite("Requests, follow-ups and stopping")
@MainActor
struct RequestTests {
    @Test("A request runs, its answer comes back and is written to the replies log")
    func answersARequest() async throws {
        let lab = try HostLab()
        lab.model.reply(print: "It is 3 pm.")
        lab.type("  what time is it  ")
        #expect(lab.started == ["what time is it"])
        #expect(lab.state.isTurnRunning)
        await lab.settle()

        let answer = try #require(lab.answers.first)
        #expect(answer.prompt == "what time is it")
        #expect(answer.printText == "It is 3 pm.")
        #expect(answer.speech == nil)
        let log = try String(contentsOf: lab.folder.appendingPathComponent("replies.md"), encoding: .utf8)
        #expect(log.contains("what time is it") && log.contains("It is 3 pm."))
    }

    @Test("A request made while a task runs is added to it, and runs next if the task was already finishing")
    func addsToARunningTask() async throws {
        let lab = try HostLab()
        lab.model.held = true
        lab.type("first")
        await eventually("the model to be asked") { lab.model.requests.count == 1 }
        lab.type("second")
        await eventually("the addition to be confirmed") { lab.received.contains(.contextAdded("second")) }
        #expect(lab.started == ["first"])

        lab.model.held = false
        await eventually("both answers") { lab.answers.count == 2 }
        #expect(lab.answered == ["first", "second"])
    }

    @Test("A request made while ctrl is talking starts at once, lets it talk on, and its answer is spoken after that")
    func duringSpeech() async throws {
        let lab = try HostLab { $0.ttsEnabled = true }
        lab.playsSpeech = false
        lab.model.reply(speak: "Here you go.", print: "")
        lab.type("first")
        await eventually("the first answer") { lab.answers.count == 1 && !lab.state.isTurnRunning }

        lab.model.reply(speak: "Notes is open.", print: "")
        lab.type("open Notes")
        #expect(lab.started == ["first", "open Notes"])
        await eventually("both to be spoken") { lab.voice.said == ["Here you go.", "Notes is open."] }
        #expect(lab.host.speech.isActive)
        #expect(!lab.received.contains { if case .stopSpeaking = $0 { true } else { false } })
        #expect(lab.model.requests.last?.contains("User (while your last reply was still being spoken): open Notes") == true)
    }

    @Test("Words that reach ctrl too late for one turn start the next, with when they were said")
    func lateWords() async throws {
        let lab = try HostLab()
        lab.model.held = true
        lab.type("first")
        await eventually("the model to be asked") { lab.model.requests.count == 1 }
        lab.type("second")
        await eventually("the addition") { lab.received.contains(.contextAdded("second")) }
        lab.clock.date += 90
        lab.model.held = false
        await eventually("both answers") { lab.answers.count == 2 }
        let request = try #require(lab.model.requests.last)
        #expect(request.contains("User (90s ago, while you were still working on the request before): second"))
    }

    @Test("The model learns that the user started talking before its reply reached them, and how much of it they heard")
    func circumstances() async throws {
        let lab = try HostLab { $0.ttsEnabled = true }
        lab.playsSpeech = false
        let long = "The meeting with Dana has moved to four on Thursday, in the small room."
        lab.model.reply(speak: "\(long) Two. Three.", print: "")
        lab.type("first")
        await eventually("the first answer") { lab.answers.count == 1 && !lab.state.isTurnRunning }
        let lines = try #require(lab.answers.first?.speech)

        lab.send(.speechEnded(through: lines[2].id, heard: lines[0].id))
        lab.clock.date += 5
        lab.send(.submit(text: "which room", source: .pushToTalk, startedAgo: 2))
        await lab.settle()
        let question = try #require(lab.model.requests.last)
        #expect(question.contains("User (after cutting off your speech, which got as far as "))
        #expect(question.contains("…to four on Thursday, in the small room.") && question.contains("): which room"))

        lab.model.reply(speak: "The one by the stairs.", print: "")
        lab.type("where is that")
        await eventually("the answer") { lab.answers.count == 3 && !lab.state.isTurnRunning }
        lab.clock.date += 1
        lab.send(.submit(text: "or the big one", source: .pushToTalk, startedAgo: 4))
        await lab.settle()
        let remark = try #require(lab.model.requests.last)
        #expect(remark.contains("User (started before your last reply reached them): or the big one"))
    }

    @Test("Saying stop ends the task and forgets what was waiting")
    func stopWord() async throws {
        let lab = try HostLab()
        lab.model.held = true
        lab.type("first")
        await eventually("the model to be asked") { lab.model.requests.count == 1 }
        lab.send(.submit(text: "OK, stop.", source: .pushToTalk))
        #expect(lab.flashes == ["Stopped"])
        await eventually("the turn to end") { !lab.state.isTurnRunning }
        #expect(lab.outcomes == [.cancelled(.stopped)])
        #expect(lab.model.requests.count == 1)
    }

    @Test("Stop in the menu ends the task and drops requests and watch follow-ups behind it")
    func stopTask() async throws {
        let lab = try HostLab()
        lab.model.held = true
        lab.type("first")
        await eventually("the model to be asked") { lab.model.requests.count == 1 }
        lab.host.handleWatchEvent(.sample("build", wakeup: .agent))
        lab.send(.stopTask)
        await eventually("the turn to end") { !lab.state.isTurnRunning }
        lab.model.held = false
        try await Task.sleep(for: .milliseconds(80))
        #expect(lab.outcomes == [.cancelled(.stopped)])
        #expect(lab.started == ["first"])
    }

    @Test("Esc Esc stops everything, cancels watches that would act, and keeps plain reminders")
    func killSwitch() async throws {
        let lab = try HostLab()
        lab.model.held = true
        lab.type("first")
        await eventually("the model to be asked") { lab.model.requests.count == 1 }
        for (label, wakeup) in [("tea", WatchWakeup.notify), ("deploy", .agent)] {
            _ = try await lab.host.watchManager.createWatch(
                .init(kind: .timer, label: label, delaySeconds: 600, wakeup: wakeup, onTrigger: "check it")
            )
        }
        lab.host.handleWatchEvent(.sample("build", wakeup: .agent))

        #expect(await lab.request(.killSwitch) == .count(1))
        await eventually("the turn to end") { !lab.state.isTurnRunning }
        await eventually("the watch list to update") { lab.state.watches.map(\.label) == ["tea"] }
        lab.model.held = false
        try await Task.sleep(for: .milliseconds(80))
        #expect(lab.started == ["first"])

        #expect(await lab.request(.cancelAllWatches) == .count(1))
        #expect(lab.state.watches.isEmpty)
    }

    @Test("What the user says after stop counts, even while the task is still ending, and what they said before it does not")
    func wordsAfterStop() async throws {
        let lab = try HostLab()
        lab.model.held = true
        lab.type("first")
        await eventually("the model to be asked") { lab.model.requests.count == 1 }
        lab.type("and this too")
        await eventually("the addition") { lab.received.contains(.contextAdded("and this too")) }
        lab.clock.date += 1
        lab.type("stop")
        lab.clock.date += 1
        lab.type("open Notes")
        await eventually("the turn to end") { lab.outcomes.count == 1 }
        lab.model.held = false
        await eventually("the answer") { lab.answers.count == 1 }
        await lab.settle()
        #expect(lab.outcomes.first == .cancelled(.stopped))
        #expect(lab.answered == ["open Notes"])
    }

    @Test("Nothing waiting starts while the user is talking, but an answer is sent with its speech all the same")
    func userIsTalking() async throws {
        let lab = try HostLab { $0.ttsEnabled = true }
        lab.model.held = true
        lab.model.reply(speak: "Here you go.", print: "")
        lab.type("first")
        await eventually("the model to be asked") { lab.model.requests.count == 1 }
        lab.send(.capturingVoice(true))
        lab.type("second")
        await eventually("the addition") { lab.received.contains(.contextAdded("second")) }
        lab.model.held = false
        await eventually("the first answer") { lab.answers.count == 1 && !lab.state.isTurnRunning }

        #expect(lab.answers[0].speech?.map(\.text) == ["Here you go."])
        #expect(lab.state.queuedPreview == "second")

        // Letting go of the key is not enough: their words may still be on the way.
        lab.send(.capturingVoice(false))
        #expect(lab.started == ["first"])
        lab.send(.resumeQueue)
        #expect(lab.started == ["first", "second"])
        await lab.settle()
    }

    @Test("Pausing or muting by voice stops the task but keeps a watch follow-up for later")
    func haltKeepsFollowUps() async throws {
        let lab = try HostLab()
        lab.model.held = true
        lab.type("first")
        await eventually("the model to be asked") { lab.model.requests.count == 1 }
        lab.host.handleWatchEvent(.sample("build", wakeup: .agent))
        lab.send(.haltTask(reason: "voice pause command"))
        await eventually("the turn to end") { lab.outcomes.count == 1 }
        lab.model.held = false
        await eventually("the follow-up") { lab.started.count == 2 }
        #expect(lab.outcomes.first == .cancelled(.stopped))
        #expect(lab.started == ["first", "Watch: build"])
        await lab.settle()
    }

    @Test("Nothing runs while an excluded app is in front")
    func excludedApp() async throws {
        let lab = try HostLab()
        lab.bringToFront("Passwords", "com.apple.Passwords")
        lab.type("read this")
        #expect(lab.flashes == ["Paused: Passwords is in Excluded Apps."])
        #expect(!lab.state.isTurnRunning)
        #expect(lab.model.requests.isEmpty)
        lab.type("stop")
        #expect(lab.flashes.last == "Stopped")
    }

    @Test("When the agent pauses, stops listening or interrupts itself, the client is told, and nothing the user said is lost")
    func sessionControl() async throws {
        let lab = try HostLab { $0.ttsEnabled = true }
        lab.playsSpeech = false
        lab.model.held = true
        lab.type("first")
        lab.send(.capturingVoice(true))
        lab.type("second")
        await eventually("the addition") { lab.received.contains(.contextAdded("second")) }
        lab.model.held = false
        await eventually("the first answer") { lab.answers.count == 1 && !lab.state.isTurnRunning }
        for action in [SessionControlAction.pauseListening, .interrupt, .stopListening] {
            lab.host.speech.add(["Something."], config: lab.host.config)
            lab.host.handleSessionControl(action, reason: nil)
            #expect(lab.received.contains(.sessionControl(action)))
            #expect(!lab.host.speech.isActive)
            #expect(lab.state.queuedPreview == "second")
        }
        lab.send(.capturingVoice(false))
        lab.send(.resumeQueue)
        await eventually("the second") { lab.answered == ["first", "second"] }
    }
}

extension WatchEvent {
    static func sample(
        _ label: String, wakeup: WatchWakeup, kind: WatchEventKind = .triggered, untrusted: Bool = false
    ) -> WatchEvent {
        WatchEvent(
            watch: WatchSummary(
                id: UUID().uuidString, kind: .timer, condition: .elapsed, label: label, wakeup: wakeup, onTrigger: "check the \(label)"
            ),
            kind: kind,
            detail: "\(label) finished.",
            carriesUntrustedContent: untrusted
        )
    }
}
