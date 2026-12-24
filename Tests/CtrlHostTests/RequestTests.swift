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

    @Test("Requests made while ctrl is talking wait, are merged, and run when it has finished")
    func waitsForSpeech() async throws {
        let lab = try HostLab { $0.ttsEnabled = true }
        lab.playsSpeech = false
        lab.model.reply(speak: "Here you go.", print: "")
        lab.type("first")
        await eventually("the first answer") { lab.answers.count == 1 && !lab.state.isTurnRunning }

        lab.type("open Notes")
        lab.type("and Safari")
        #expect(lab.state.queuedPreview == "open Notes and Safari")
        #expect(lab.started == ["first"])

        let last = try #require(lab.answers.first?.speech?.last)
        lab.send(.speechEnded(through: last.id, interrupted: false))
        #expect(lab.state.queuedPreview == "")
        await eventually("the merged request") { lab.answers.count == 2 }
        #expect(lab.answered == ["first", "open Notes and Safari"])
    }

    @Test("A waiting request that has gone stale is skipped, and ctrl says so")
    func skipsStaleRequests() async throws {
        let lab = try HostLab { $0.ttsEnabled = true }
        lab.playsSpeech = false
        lab.model.reply(speak: "Here you go.", print: "")
        lab.type("first")
        await eventually("the first answer") { lab.answers.count == 1 && !lab.state.isTurnRunning }
        lab.type("open Notes")

        lab.clock.date += 120
        lab.send(.speechEnded(through: 1, interrupted: false))
        #expect(lab.state.queuedPreview == "")
        #expect(lab.notices.map(\.title) == ["Skipped old request"])
        #expect(lab.started == ["first"])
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
        await eventually("the watch list to update") { lab.state.watchLabels == ["tea"] }
        lab.model.held = false
        try await Task.sleep(for: .milliseconds(80))
        #expect(lab.started == ["first"])

        #expect(await lab.request(.cancelAllWatches) == .count(1))
        #expect(lab.state.watchLabels.isEmpty)
    }

    @Test("The user taking over ends the task, but ordinary typing does not end a running command")
    func takeover() async throws {
        let lab = try HostLab()
        #expect(!lab.presence.agentBusy())
        lab.model.held = true
        lab.type("first")
        #expect(lab.presence.agentBusy())
        lab.host.activeTool = "run_command"
        #expect(!lab.presence.agentBusy())
        lab.host.activeTool = "pointer"
        #expect(lab.presence.agentBusy())

        await eventually("the model to be asked") { lab.model.requests.count == 1 }
        lab.presence.onUserTakeover?()
        await eventually("the turn to end") { !lab.state.isTurnRunning }
        #expect(lab.outcomes == [.cancelled(.stopped)])
    }

    @Test("Nothing waiting starts while the user is talking, and an answer then is shown instead of spoken")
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

        #expect(lab.answers[0].speech == nil)
        #expect(lab.answers[0].speakText == "Here you go.")
        #expect(lab.voice.said.isEmpty)
        #expect(lab.state.queuedPreview == "second")

        // Letting go of the key is not enough: their words may still be on the way.
        lab.send(.capturingVoice(false))
        #expect(lab.started == ["first"])
        lab.send(.resumeQueue)
        #expect(lab.started == ["first", "second"])
        await lab.settle()
    }

    @Test("Interrupting ctrl's speech by voice drops what was waiting and what was left to say")
    func bargeIn() async throws {
        let lab = try HostLab { $0.ttsEnabled = true }
        lab.playsSpeech = false
        lab.model.reply(speak: "One. Two. Three.", print: "")
        lab.type("first")
        await eventually("the first answer") { lab.answers.count == 1 && !lab.state.isTurnRunning }
        lab.type("second")
        let last = try #require(lab.answers.first?.speech?.last)

        lab.send(.clearQueue)
        lab.send(.speechEnded(through: last.id, interrupted: true))
        #expect(lab.state.queuedPreview == "")
        #expect(lab.started == ["first"])
        #expect(!lab.host.speech.isActive)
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

    @Test("When the agent pauses, stops listening or interrupts itself, the client is told and nothing waiting is left")
    func sessionControl() async throws {
        let lab = try HostLab { $0.ttsEnabled = true }
        lab.playsSpeech = false
        lab.model.reply(speak: "Here you go.", print: "")
        lab.type("first")
        await eventually("the first answer") { lab.answers.count == 1 && !lab.state.isTurnRunning }
        for action in [SessionControlAction.pauseListening, .interrupt, .stopListening] {
            lab.host.speech.add(["Something."], config: lab.host.config)
            lab.type("second")
            #expect(lab.state.queuedPreview == "second")
            lab.host.handleSessionControl(action, reason: nil)
            #expect(lab.received.contains(.sessionControl(action)))
            #expect(lab.state.queuedPreview == "")
            #expect(!lab.host.speech.isActive)
        }
        #expect(lab.started == ["first"])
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
