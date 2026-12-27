import CtrlCore
import CtrlInference
import CtrlLink
import CtrlSystem
import Foundation
import Testing

@testable import CtrlAgent
@testable import CtrlHost

@Suite("Watches")
@MainActor
struct WatchTests {
    @Test("A plain reminder is shown, spoken and logged without asking the model")
    func reminder() async throws {
        let lab = try HostLab { $0.ttsEnabled = true }
        lab.host.handleWatchEvent(.sample("tea", wakeup: .notify))
        let notice = try #require(lab.notices.first)
        #expect(notice.title == "Watch: tea")
        #expect(notice.text == "tea finished.")
        #expect(notice.speech?.map(\.text) == ["tea finished."])
        await eventually("the audio") { lab.clips == ["tea finished."] }
        #expect(lab.model.requests.isEmpty)
        let log = try String(contentsOf: lab.folder.appendingPathComponent("replies.md"), encoding: .utf8)
        #expect(log.contains("tea finished."))
    }

    @Test("A reminder during the user's own words is sent with its speech, which the client plays once they have finished")
    func reminderWhileTalking() throws {
        let lab = try HostLab { $0.ttsEnabled = true }
        lab.send(.capturingVoice(true))
        lab.host.handleWatchEvent(.sample("tea", wakeup: .notify))
        #expect(lab.notices.count == 1)
        #expect(lab.notices.first?.speech?.count == 1)
    }

    @Test("A follow-up waits until nobody is talking and no excluded app is in front, but not for the user to be idle")
    func followUpWaits() async throws {
        let lab = try HostLab()
        lab.presence.idleSeconds = 0
        lab.send(.capturingVoice(true))
        lab.bringToFront("Passwords", "com.apple.Passwords")
        lab.host.handleWatchEvent(.sample("build", wakeup: .agent))

        try await Task.sleep(for: .milliseconds(60))
        #expect(lab.started.isEmpty)
        lab.send(.capturingVoice(false))
        try await Task.sleep(for: .milliseconds(60))
        #expect(lab.started.isEmpty)
        lab.bringToFront("Notes", "com.apple.Notes")
        await eventually("the follow-up") { lab.answers.count == 1 }
        #expect(lab.started == ["Watch: build"])
        #expect(lab.answered == ["check the build"])
        #expect(lab.model.requests.first?.contains("[Background Watch Triggered: build] build finished.") == true)
    }

    @Test("The client sees what each watch waits for, what comes next, and when it has happened, and can cancel one")
    func watchList() async throws {
        let lab = try HostLab()
        lab.send(.capturingVoice(true))
        _ = try await lab.host.watchManager.createWatch(.init(kind: .timer, label: "tea", delaySeconds: 600))
        let folder = lab.folder.path
        _ = try await lab.host.watchManager.createWatch(
            .init(kind: .file, label: "export", target: folder, condition: .newFile, wakeup: .agent, onTrigger: "open it")
        )
        lab.host.handleWatchEvent(.sample("build", wakeup: .agent))
        await eventually("three watches") { lab.state.watches.count == 3 }

        let (tea, export, build) = (lab.state.watches[0], lab.state.watches[1], lab.state.watches[2])
        guard case .timer(let due) = tea.status else { return #expect(Bool(false), "\(tea.status)") }
        #expect(abs(due.timeIntervalSinceNow - 600) < 5)
        #expect(tea.nextStep == nil)
        guard case .waiting(let what, nil) = export.status else { return #expect(Bool(false), "\(export.status)") }
        #expect(what == "a new file in \(lab.folder.lastPathComponent)")
        #expect(export.nextStep == "open it")
        #expect(build.status == .happened)
        #expect(build.nextStep == "check the build")

        #expect(await lab.request(.cancelWatch(id: export.id)) == .count(1))
        #expect(lab.state.watches.map(\.label) == ["tea", "build"])
        #expect(await lab.request(.cancelWatch(id: build.id)) == .count(1))
        #expect(await lab.request(.cancelWatch(id: build.id)) == .count(0))
        lab.send(.capturingVoice(false))
        try await Task.sleep(for: .milliseconds(60))
        #expect(lab.started.isEmpty)
        #expect(await lab.request(.cancelAllWatches) == .count(1))
    }

    @Test("Every follow-up gets its turn, however many there are")
    func manyFollowUps() async throws {
        let lab = try HostLab()
        lab.send(.capturingVoice(true))
        for i in 1...12 { lab.host.handleWatchEvent(.sample("job \(i)", wakeup: .agent)) }
        lab.send(.capturingVoice(false))
        await eventually("all of them") { lab.answers.count == 12 }
        #expect(lab.started == (1...12).map { "Watch: job \($0)" })
        #expect(lab.notices.isEmpty)
    }

    @Test("A watch that times out or fails is announced even if it was meant for the agent")
    func failedWatch() throws {
        let lab = try HostLab()
        lab.host.handleWatchEvent(.sample("build", wakeup: .agent, kind: .timedOut))
        #expect(lab.notices.map(\.title) == ["Watch: build"])
        #expect(lab.started.isEmpty)
    }
}

@Suite("Setup from the client")
@MainActor
struct SetupTests {
    @Test("Starting checks the server, warms the thread and picks a model when only one is offered")
    func start() async throws {
        let lab = try HostLab { $0.modelID = "" }
        lab.model.models = .success([ModelInfo(id: "qwen")])
        await lab.host.start()
        #expect(lab.state.connection == .ready)
        #expect(lab.state.modelIDs == ["qwen"])
        #expect(lab.host.config.modelID == "qwen")
        #expect(lab.saved.last?.modelID == "qwen")
        let told = lab.received.compactMap { if case .settings(let settings) = $0 { settings.modelID } else { nil } }
        #expect(told == ["qwen"])
    }

    @Test("The core starts at login unless that is switched off, and says when macOS refuses")
    func startsAtLogin() async throws {
        let lab = try HostLab()
        await lab.host.start()
        #expect(lab.loginItems.asked == [true])
        #expect(lab.state.loginItemProblem == nil)

        var settings = lab.host.config
        settings.ttsRate = 1.5
        lab.send(.changeSettings(settings))
        #expect(lab.loginItems.asked == [true], "another setting is none of macOS's business")
        settings.startsAtLogin = false
        lab.send(.changeSettings(settings))
        #expect(lab.loginItems.asked == [true, false])
        #expect(lab.saved.last?.startsAtLogin == false)

        lab.loginItems.refusal = "Switched off."
        settings.startsAtLogin = true
        lab.send(.changeSettings(settings))
        #expect(lab.state.loginItemProblem == "Switched off.")
    }

    @Test("The client learns how much the model can read, and nothing old after a change of server")
    func contextWindow() async throws {
        let lab = try HostLab { $0.modelID = "qwen" }
        lab.model.models = .success([ModelInfo(id: "other", nCtx: 1_000), ModelInfo(id: "qwen", nCtx: 262_144)])
        await lab.host.start()
        #expect(lab.state.contextWindow == 262_144)
        #expect(await lab.host.coordinator?.contextWindow == 262_144)
        let length = lab.state.conversationTokens
        #expect(length > 0)
        lab.host.receive(.submit(text: String(repeating: "Tell me more. ", count: 500), source: .commandBar))
        await eventually("the longer conversation") { !lab.state.isTurnRunning && lab.state.conversationTokens > length + 1_000 }

        lab.model.models = .failure(.httpStatus(401, "{}"))
        var settings = lab.host.config
        settings.serverBaseURL = URL(string: "http://localhost:9/v1")!
        settings.contextLimit = 50_000
        lab.host.receive(.changeSettings(settings))
        await eventually("the new server") { lab.state.connection == .error }
        #expect(lab.state.contextWindow == nil)
        #expect(await lab.host.coordinator?.roomForConversation == 40_000)
        #expect(lab.saved.last?.contextLimit == 50_000)
    }

    @Test("A server that refuses the key says so")
    func refusedKey() async throws {
        let lab = try HostLab()
        lab.model.models = .failure(.httpStatus(401, "{}"))
        await lab.host.start()
        #expect(lab.state.connection == .error)
        #expect(lab.state.connectionText == "No API key saved for localhost (HTTP 401)")
    }

    @Test("Keys are saved for the server in use, reported only as saved, and never sent back")
    func keys() async throws {
        let lab = try HostLab()
        #expect(await lab.request(.setKey(.inference, value: "sk-very-secret")) == .done(true))
        #expect(lab.state.hasInferenceKey)
        #expect(try lab.secrets.read(.inferenceAPIKey, for: URL(string: "http://localhost:8080/v1")!) == "sk-very-secret")
        #expect(await lab.request(.setKey(.speech, value: "sk-also-secret")) == .done(true))
        #expect(lab.state.hasSpeechKey)

        let elsewhere = URL(string: "https://api.example.com/v1")!
        #expect(await lab.request(.connect(url: elsewhere, modelID: "m2", newKey: "sk-third-secret")) == .done(true))
        #expect(lab.state.hasInferenceKey)
        #expect(!lab.state.hasSpeechKey)
        #expect(lab.host.config.serverBaseURL == elsewhere)
        #expect(lab.saved.last?.modelID == "m2")

        #expect(await lab.request(.setKey(.inference, value: nil)) == .done(true))
        #expect(!lab.state.hasInferenceKey)
        await eventually("the server check") { lab.state.connection != .connecting }
        #expect(!lab.wireText.contains("secret"))
    }

    @Test("Without a speech server there is nowhere to save its key, and that is reported")
    func speechKeyNeedsAServer() async throws {
        let lab = try HostLab { $0.apiProtocol = .anthropic }
        #expect(await lab.request(.setKey(.speech, value: "sk")) == .done(false))
        #expect(lab.state.keyError == HostSettings.missingSpeechServer)
    }

    @Test("Changing the server forgets the old one's models, and the running task carries on with the new one")
    func changeServer() async throws {
        let lab = try HostLab()
        lab.model.models = .success([ModelInfo(id: "test-model")])
        await lab.host.start()
        lab.model.held = true
        lab.type("first")
        await eventually("the model to be asked") { lab.model.requests.count == 2 }

        var settings = lab.host.config
        settings.serverBaseURL = URL(string: "http://localhost:1234/v1")!
        lab.send(.changeSettings(settings))
        #expect(lab.state.modelIDs.isEmpty)
        await eventually("the new model to be asked") { lab.model.requests.count == 3 }
        #expect(lab.model.requests[2] == lab.model.requests[1])
        lab.model.held = false
        await eventually("the new server") { lab.state.connection == .ready }
        await lab.settle()
        #expect(lab.answered == ["first"])
        #expect(lab.saved.last == settings)
    }

    @Test("Turning speech off silences ctrl, and the conversation goes on")
    func turnSpeechOff() async throws {
        let lab = try HostLab { $0.ttsEnabled = true }
        lab.type("hello")
        await lab.settle()
        lab.playsSpeech = false
        lab.send(.testVoice)
        #expect(lab.host.speech.isActive)
        var settings = lab.host.config
        settings.ttsEnabled = false
        lab.send(.changeSettings(settings))
        #expect(!lab.host.speech.isActive)
        lab.model.reply(print: "Still here.")
        lab.type("and now?")
        await lab.settle()
        #expect(lab.model.requests.last?.contains("Speech was turned off") == true)
        #expect(lab.answers.last?.printText == "Still here.")
    }

    @Test("A core that is started again goes on with the conversation")
    func startAgain() async throws {
        let first = try HostLab()
        first.type("remember the milk")
        await first.settle()
        first.host.shutdown()

        let second = try HostLab(store: first.host.store)
        second.model.models = .success([ModelInfo(id: "test-model")])
        await second.host.start()
        #expect(second.state.connection == .ready)
        #expect(second.model.requests.last?.contains("You were off since") == true)
        let thread = try #require(await second.host.coordinator?.thread)
        #expect(thread.messages.contains { "\($0)".contains("remember the milk") })
    }

    @Test("Once the user has been away for a while, ctrl writes its journal and shows it")
    func writesJournal() async throws {
        let lab = try HostLab(tidyUpSeconds: 0.02)
        lab.model.reply()
        lab.model.journal("Fixed the Zyx build.")
        lab.type("fix it")
        await eventually("the journal") {
            lab.received.contains { if case .memory(.journal(let entries)) = $0 { entries.map(\.text) == ["Fixed the Zyx build."] } else { false } }
        }
        #expect(lab.outcomes.count == 1 && lab.notices.isEmpty)
    }

    @Test("A core that can't read its conversation says so instead of starting over")
    func unreadableConversation() async throws {
        let store = try CtrlStore(path: ":memory:")
        try store.saveConversation(state: "{}", from: 0, messages: [], at: Date())
        let lab = try HostLab(store: store)
        #expect(lab.state.connection == .error)
        #expect(lab.host.coordinator == nil)
        #expect(try store.loadConversation()?.state == "{}")
    }

    @Test("A client that connects is sent everything it shows")
    func attach() throws {
        let lab = try HostLab()
        try #require(lab.host.store).saveProfile("Uses GhosttyPro daily")
        var received: [HostMessage] = []
        lab.host.attach { received.append($0) }

        #expect(received.contains(.settings(lab.host.config)))
        #expect(received.contains(.state(lab.state)))
        #expect(received.contains(.memory(.profile("Uses GhosttyPro daily"))))
        let words = received.compactMap { message -> [String]? in if case .vocabulary(let words) = message { words } else { nil } }.last ?? []
        #expect(words.contains("sfnx") && words.contains("Ghostty") && words.contains("GhosttyPro"))
        let inventory = received.compactMap { if case .memory(.inventory(let text)) = $0 { text } else { nil } }
        #expect(inventory.first?.contains("sfnx") == true)
        #expect(lab.state.hasAccessibility && !lab.state.hasScreenRecording)
    }

    @Test("Words and journal entries a task adds are there for the client as soon as it ends")
    func learnedDuringATask() async throws {
        let lab = try HostLab()
        let store = try #require(lab.host.store)
        lab.model.held = true
        lab.type("first")
        await eventually("the model to be asked") { lab.model.requests.count == 1 }
        try store.upsertHotword(term: "Zyx", source: "learned_stt", pinned: false)
        try store.addJournalEntry("Fixed the Zyx build", from: 1, to: 2)
        lab.model.held = false
        await lab.settle()
        #expect(lab.received.contains { if case .vocabulary(let words) = $0 { words.contains("Zyx") } else { false } })
        #expect(lab.received.contains {
            if case .memory(.journal(let found)) = $0 { found.contains { $0.text.contains("Zyx") } } else { false }
        })
    }

    @Test("Edits to what ctrl remembers come back as updates, and new words reach dictation")
    func memoryEdits() throws {
        let lab = try HostLab()
        lab.send(.edit(.addHotword("Zyx", pinned: true)))
        var vocabulary: [String] {
            lab.received.compactMap { message -> [String]? in if case .vocabulary(let words) = message { words } else { nil } }.last ?? []
        }
        var hotwords: [HotwordRecord] {
            lab.received.compactMap { message -> [HotwordRecord]? in if case .memory(.hotwords(let words)) = message { words } else { nil } }.last ?? []
        }
        #expect(vocabulary.first == "Zyx")
        #expect(hotwords.map(\.term) == ["Zyx"] && hotwords[0].pinned)
        lab.send(.edit(.pinHotword("Zyx", pinned: false)))
        #expect(hotwords.map(\.pinned) == [false])
        lab.send(.edit(.deleteHotword("Zyx")))
        #expect(hotwords.isEmpty)
        #expect(!vocabulary.contains("Zyx"))

        lab.send(.edit(.saveProfile("Calls it FrobNicator")))
        #expect(try lab.host.store?.loadProfile() == "Calls it FrobNicator")
        #expect(vocabulary.contains("FrobNicator"))
    }
}
