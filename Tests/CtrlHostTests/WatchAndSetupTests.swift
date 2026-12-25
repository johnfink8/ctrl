import CtrlCore
import CtrlInference
import CtrlLink
import CtrlSystem
import Foundation
import Testing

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
        #expect(lab.state.keyError == CtrlConfig.missingSpeechServer)
    }

    @Test("Changing the server stops the running task and forgets the old server's models")
    func changeServer() async throws {
        let lab = try HostLab()
        lab.model.models = .success([ModelInfo(id: "test-model")])
        await lab.host.start()
        lab.model.held = true
        lab.type("first")
        await eventually("the model to be asked") { lab.model.requests.count == 2 }

        var settings = lab.host.config.host
        settings.serverBaseURL = URL(string: "http://localhost:1234/v1")!
        lab.send(.changeSettings(settings))
        #expect(lab.state.modelIDs.isEmpty)
        await eventually("the turn to end") { !lab.state.isTurnRunning }
        #expect(lab.outcomes == [.cancelled(.stopped)])
        lab.model.held = false
        await eventually("the new server") { lab.state.connection == .ready }
        #expect(lab.saved.last == settings)
    }

    @Test("Turning speech off silences ctrl and starts a new thread")
    func turnSpeechOff() async throws {
        let lab = try HostLab { $0.ttsEnabled = true }
        lab.playsSpeech = false
        lab.send(.testVoice)
        #expect(lab.host.speech.isActive)
        var settings = lab.host.config.host
        settings.ttsEnabled = false
        lab.send(.changeSettings(settings))
        #expect(!lab.host.speech.isActive)
        await eventually("the new thread") { lab.state.connectionText.contains("New thread") }
        #expect(lab.received.contains(.clearStatus))
    }

    @Test("A client that connects is sent everything it shows")
    func attach() throws {
        let lab = try HostLab()
        try #require(lab.host.store).saveProfile("Uses GhosttyPro daily")
        var received: [HostMessage] = []
        lab.host.attach { received.append($0) }

        #expect(received.contains(.settings(lab.host.config.host)))
        #expect(received.contains(.state(lab.state)))
        #expect(received.contains(.memory(.profile("Uses GhosttyPro daily"))))
        let words = received.compactMap { message -> [String]? in if case .vocabulary(let words) = message { words } else { nil } }.last ?? []
        #expect(words.contains("sfnx") && words.contains("Ghostty") && words.contains("GhosttyPro"))
        let inventory = received.compactMap { if case .memory(.inventory(let text)) = $0 { text } else { nil } }
        #expect(inventory.first?.contains("sfnx") == true)
        #expect(lab.state.hasAccessibility && !lab.state.hasScreenRecording)
    }

    @Test("Words and history a task adds are there for the client as soon as it ends")
    func learnedDuringATask() async throws {
        let lab = try HostLab()
        let store = try #require(lab.host.store)
        lab.model.held = true
        lab.type("first")
        await eventually("the model to be asked") { lab.model.requests.count == 1 }
        try store.upsertHotword(term: "Zyx", source: "learned_stt", pinned: false)
        try store.ensureThread(id: "old")
        try store.replaceHistoryForThread(
            threadID: "old", entries: [HistoryEntryRecord(summary: "Fixed the Zyx build")], threadSummary: nil,
            summarySource: "reflected", indexedTraceCount: 1
        )
        lab.model.held = false
        await lab.settle()
        #expect(lab.received.contains { if case .vocabulary(let words) = $0 { words.contains("Zyx") } else { false } })
        #expect(lab.received.contains {
            if case .memory(.history(let found)) = $0 { found.contains { $0.summary.contains("Zyx") } } else { false }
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

@Suite("Which half owns a setting")
struct SettingsOwnershipTests {
    @Test("Every setting belongs to exactly one half, so a new one needs a decision")
    func everySettingHasAnOwner() throws {
        func names(_ value: some Encodable) throws -> Set<String> {
            let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(value))
            return Set(try #require(object as? [String: Any]).keys)
        }
        var config = CtrlConfig()
        config.sttServerURL = URL(string: "http://a")
        config.ttsServerURL = URL(string: "http://b")
        config.microphoneDeviceID = 1
        config.microphoneDeviceUID = "mic"
        config.ttsVoiceIdentifier = "voice"
        let client: Set<String> = [
            "schemaVersion", "sttBackend", "sttServerURL", "sttModelID", "sttLocaleIdentifier", "sttTimeoutSeconds",
            "pushToTalkTrigger", "modifierHoldThresholdMs", "commandBarShortcut", "microphoneDeviceID", "microphoneDeviceUID",
            "liveVADEnabled", "vadSensitivity", "vadSilenceMs", "ttsVoiceIdentifier", "showAnswerPanelWithTTS", "usesRemoteCore",
        ]
        let host = try names(config.host)
        #expect(host.isDisjoint(with: client))
        #expect(try names(config) == host.union(client))
    }

    @Test("Applying the core's settings changes nothing else, and loses nothing")
    func roundTrip() {
        var source = CtrlConfig()
        source.apiProtocol = .anthropic
        source.serverBaseURL = URL(string: "http://elsewhere/v1")!
        source.modelID = "m"
        source.thinkingMode = .off
        source.thinkingParameterStyle = .standard
        source.coordinateSpace = .pixels
        source.excludedBundleIDs = ["a"]
        source.maxScreenshotEdge = 3
        source.jpegQuality = 0.4
        source.ttsEnabled = false
        source.ttsBackend = .appleSystem
        source.ttsParadeeVoice = "am_puck"
        source.ttsRate = 1.5
        source.ttsServerURL = URL(string: "http://speech/v1")
        source.ttsServerModel = "tts"
        source.ttsServerVoice = "v"
        source.sttModelID = "client only"
        var target = CtrlConfig()
        target.host = source.host
        #expect(target.host == source.host)
        target.sttModelID = source.sttModelID
        #expect(target == source)
    }
}
