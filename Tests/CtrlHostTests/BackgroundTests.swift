import CtrlCore
import CtrlLink
import Foundation
import Testing

@testable import CtrlHost

@Suite("Work in the background")
@MainActor
struct BackgroundTests {
    /// A lab in which "run the tests" has started a command that goes on until it is let go or stopped.
    private func labWithRunningTests(speech: Bool = false, saying remark: String = "", playsSpeech: Bool = true) async throws -> HostLab {
        let lab = try HostLab { $0.ttsEnabled = speech }
        lab.playsSpeech = playsSpeech
        await lab.desktop.holdCommands(true)
        lab.model.run("npm test")
        lab.model.reply(speak: speech ? remark : nil, print: speech ? "" : remark)
        lab.type("run the tests")
        await lab.settle()
        await eventually("the command to be listed") { lab.state.watches.count == 1 }
        return lab
    }

    @Test("Running work is listed, and ctrl wakes up for its result as soon as nobody is talking")
    func wakesUp() async throws {
        let lab = try await labWithRunningTests()
        let shown = try #require(lab.state.watches.first)
        #expect(shown.id == "b1" && shown.label == "npm test" && shown.nextStep == nil)
        guard case .running(let since) = shown.status else { return #expect(Bool(false), "\(shown.status)") }
        #expect(abs(since.timeIntervalSinceNow) < 5)

        lab.presence.idleSeconds = 0
        lab.send(.capturingVoice(true))
        lab.model.reply(print: "The tests pass.")
        await lab.desktop.holdCommands(false)
        await eventually("the work to finish") { lab.state.watches.map(\.status) == [.finished] }
        try await Task.sleep(for: .milliseconds(60))
        #expect(lab.started == ["run the tests"])

        lab.send(.capturingVoice(false))
        await eventually("the answer") { lab.answers.last?.printText == "The tests pass." }
        #expect(lab.started == ["run the tests", "Finished: npm test"])
        #expect(lab.model.requests.last?.contains("<background_result id=") == true)
        await eventually("an empty list") { lab.state.watches.isEmpty }
        await lab.settle()
        try await Task.sleep(for: .milliseconds(60))
        #expect(lab.started.count == 2)
    }

    @Test("A reply about running work is spoken at once, and the result is told after it, not over it")
    func remarks() async throws {
        let lab = try await labWithRunningTests(speech: true, saying: "Running the tests.", playsSpeech: false)
        let line = try #require(lab.answers.first?.speech?.first)
        #expect(line.text == "Running the tests.")
        await eventually("the reply to be spoken") { lab.voice.said == ["Running the tests."] }

        lab.model.reply(speak: "They pass.", print: "")
        await lab.desktop.holdCommands(false)
        try await Task.sleep(for: .milliseconds(150))
        #expect(lab.voice.said == ["Running the tests."])
        lab.send(.speechEnded(through: line.id, heard: Double(line.id)))
        await eventually("the result") { lab.voice.said == ["Running the tests.", "They pass."] }
    }

    @Test("An answer to something else is spoken at once while work goes on")
    func otherAnswers() async throws {
        let lab = try await labWithRunningTests(speech: true)
        lab.model.reply(speak: "It is noon.", print: "")
        lab.type("what time is it")
        await eventually("the answer") { lab.answers.count == 2 }
        #expect(lab.answers.last?.speech?.map(\.text) == ["It is noon."])
    }

    @Test("Stop ends the task and leaves the work, unless ctrl has been quiet for a while")
    func stopWord() async throws {
        let lab = try await labWithRunningTests()
        lab.model.held = true
        lab.type("what time is it")
        await eventually("the model to be asked") { lab.model.requests.last?.contains("what time is it") == true }
        lab.type("stop")
        await eventually("the turn to end") { !lab.state.isTurnRunning }
        lab.type("stop")
        #expect(lab.flashes.first == "Stopped. Still running: npm test")
        #expect(lab.flashes.last == "Still running: npm test", "a moment later, stop still means that turn")
        try await Task.sleep(for: .milliseconds(30))
        #expect(lab.state.watches.count == 1)

        lab.clock.date += 10
        lab.type("stop")
        #expect(lab.flashes.last == "Stopped: npm test")
        await eventually("the work to be gone") { lab.state.watches.isEmpty }
        #expect(await lab.desktop.executedActions.last == "stopped:npm test")
        let asked = lab.model.requests.count
        lab.model.held = false
        try await Task.sleep(for: .milliseconds(60))
        #expect(lab.model.requests.count == asked)
    }

    @Test("Stop ends the work at once if starting it was the last thing ctrl did, or is part of what it is doing")
    func stopWhatWasJustStarted() async throws {
        let lab = try await labWithRunningTests()
        lab.type("stop")
        #expect(lab.flashes == ["Stopped: npm test"])
        await eventually("the work to be gone") { lab.state.watches.isEmpty }

        let cut = try HostLab()
        await cut.desktop.holdCommands(true)
        cut.model.run("npm test")
        cut.model.holdFrom = cut.model.requests.count + 2
        cut.type("run the tests")
        await eventually("the work to be listed") { cut.state.watches.count == 1 && cut.model.requests.count >= cut.model.holdFrom }
        cut.type("stop")
        await eventually("the work to be gone") { cut.state.watches.isEmpty && !cut.state.isTurnRunning }
        #expect(cut.flashes == ["Stopped"])
    }

    @Test("Stop during a turn also keeps finished work from waking ctrl right after")
    func stopHoldsResults() async throws {
        let lab = try await labWithRunningTests()
        lab.model.held = true
        lab.type("what time is it")
        await eventually("the model to be asked") { lab.model.requests.last?.contains("what time is it") == true }
        await lab.desktop.holdCommands(false)
        await eventually("the work to finish") { lab.state.watches.map(\.status) == [.finished] }
        lab.type("stop")
        await eventually("the turn to end") { !lab.state.isTurnRunning }
        lab.model.held = false
        try await Task.sleep(for: .milliseconds(80))
        #expect(lab.started == ["run the tests", "what time is it"])
        lab.type("and the tests?")
        await lab.settle()
        #expect(lab.model.requests.last?.contains("<background_result") == true)
    }

    @Test("The menu can stop one piece of work or all, and Esc Esc stops everything")
    func menu() async throws {
        let one = try await labWithRunningTests()
        #expect(await one.request(.cancelWatch(id: "b1")) == .count(1))
        #expect(one.state.watches.isEmpty)
        #expect(await one.request(.cancelWatch(id: "b1")) == .count(0))

        for request in [HostRequest.cancelAllWatches, .killSwitch] {
            let lab = try await labWithRunningTests()
            #expect(await lab.request(request) == .count(1))
            await eventually("an empty list") { lab.state.watches.isEmpty }
            await eventually("the command to end") { lab.started == ["run the tests"] && !lab.state.isTurnRunning }
        }

        let busy = try await labWithRunningTests()
        busy.model.held = true
        busy.type("what time is it")
        await eventually("the model to be asked") { busy.model.requests.last?.contains("what time is it") == true }
        #expect(await busy.request(.killSwitch) == .count(1))
        await eventually("the turn to end") { !busy.state.isTurnRunning }
        #expect(busy.flashes.allSatisfy { !$0.contains("Still running") }, "\(busy.flashes)")
    }

    @Test("Work goes on when the model server is replaced, and the new model gets the result")
    func newServer() async throws {
        let lab = try await labWithRunningTests()
        var settings = lab.host.config
        settings.serverBaseURL = URL(string: "http://localhost:1234/v1")!
        lab.send(.changeSettings(settings))
        await lab.desktop.holdCommands(false)
        await eventually("the new model to be asked") { lab.model.requests.last?.contains("<background_result") == true }
    }
}
