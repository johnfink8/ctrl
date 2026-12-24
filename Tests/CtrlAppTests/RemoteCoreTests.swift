import CtrlCore
import CtrlHost
import Foundation
import Testing

@testable import CtrlApp
@testable import CtrlLink

/// Stands in for the core on another machine: a real encrypted connection, with the test deciding what it says.
@MainActor
private final class OtherMachine {
    private let vault = InMemoryLinkVault()
    private var server: LinkServer!
    private var port: UInt16 = 0
    private(set) var received: [ClientMessage] = []
    private(set) var connects = 0
    private(set) var say: (HostMessage) -> Void = { _ in }
    var state = HostState()
    var settings = CtrlConfig().host

    init() async {
        settings.modelID = "other-model"
        state.connection = .ready
        state.connectionText = "Ready"
        await turnOn()
        guard case .listening(let port) = server.state else { return }
        self.port = port
    }

    /// The same machine at the same address, as after a restart.
    func turnOn() async {
        let server = LinkServer(name: "Other machine", vault: vault)
        server.onConnect = { [weak self] send in
            guard let self else { return }
            self.connects += 1
            self.say = send
            send(.settings(self.settings))
            send(.state(self.state))
        }
        server.onMessage = { [weak self] message in
            self?.received.append(message)
            if case .request(let id, .killSwitch) = message { self?.say(.reply(id: id, .count(0))) }
        }
        server.start(port: port)
        self.server = server
        await eventually("the other machine to listen") {
            if case .listening = server.state { true } else { false }
        }
    }

    func turnOff() { server.stop() }

    var address: String { "127.0.0.1:\(port)" }

    func newCode() -> String {
        server.startPairing()
        return server.pairing!.code.text
    }

    var submitted: [String] {
        received.compactMap { if case .submit(let text, _) = $0 { text } else { nil } }
    }

    var killSwitches: Int {
        received.count { if case .request(_, .killSwitch) = $0 { true } else { false } }
    }
}

private struct BrokenVault: LinkVault {
    struct Locked: LocalizedError { var errorDescription: String? { "the Keychain is locked" } }
    func read(_ name: String) throws -> Data? { throw Locked() }
    func write(_ data: Data?, _ name: String) throws { throw Locked() }
}

/// The app without its windows, microphone or hotkeys, and with everything it saves kept in memory.
@MainActor
private final class MacApp {
    let settings: CtrlConfigStore
    let vault: any LinkVault
    private(set) var controller: AppController!
    private(set) var localCores = 0
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ctrl-app-\(UUID().uuidString)")

    init(settings: CtrlConfigStore? = nil, vault: any LinkVault = InMemoryLinkVault()) throws {
        self.settings = settings ?? CtrlConfigStore(backing: InMemoryConfigBacking())
        self.vault = vault
        if settings == nil {
            var config = CtrlConfig()
            config.serverBaseURL = URL(string: "http://127.0.0.1:1/v1")!
            config.modelID = "local-model"
            try self.settings.save(config)
        }
        controller = AppController(
            configStore: self.settings, secretStore: InMemorySecretStore(), vault: vault
        ) { [weak self, folder, settings = self.settings] host, presence in
            self?.localCores += 1
            var services = HostServices.live(
                presence: presence, secretStore: InMemorySecretStore(), engines: [:],
                saveSettings: { new in try settings.update { $0.host = new } }
            )
            services.openStore = { try CtrlStore(path: ":memory:") }
            services.skillStore = SkillStore(rootDirectory: folder)
            services.builtInSkills = nil
            services.replyLog = ReplyLogWriter(fileURL: folder.appendingPathComponent("replies.md"), enabled: false)
            services.systemPrompt = { "test" }
            return AgentHost(settings: host, services: services)
        }
    }

    deinit { try? FileManager.default.removeItem(at: folder) }

    func pair(with other: OtherMachine) async {
        let paired = await controller.pair(address: other.address, code: other.newCode())
        #expect(paired, "\(controller.pairingError ?? "")")
        await connected()
    }

    func connected() async {
        await eventually("the app to connect") {
            self.controller.linkState == .connected && self.controller.core.connection == .ready
        }
    }

    func disconnected() async {
        await eventually("the app to notice") { !self.controller.isCoreConnected }
    }

    var panel: String { controller.answerDeck.visibleEntries.map { "\($0.prompt): \($0.text)" }.joined(separator: "\n") }
    var error: String { if case .error(let text) = controller.hudState { text } else { "" } }
}

@MainActor
private func eventually(
    _ what: String, seconds: Double = 5, sourceLocation: SourceLocation = #_sourceLocation, _ condition: () -> Bool
) async {
    let limit = ContinuousClock.now + .seconds(seconds)
    while ContinuousClock.now < limit {
        if condition() { return }
        try? await Task.sleep(for: .milliseconds(5))
    }
    Issue.record("Timed out waiting for \(what)", sourceLocation: sourceLocation)
}

@Suite("Working with a core on another machine")
@MainActor
struct RemoteCoreTests {
    @Test("Pairing switches to the other machine, and its settings stay its own")
    func pairing() async throws {
        let other = await OtherMachine()
        let app = try MacApp()
        #expect(app.controller.config.modelID == "local-model")
        #expect(app.localCores == 1)

        await app.pair(with: other)
        #expect(app.controller.coreName == "Other machine")
        #expect(app.controller.statusText == "Other machine: Ready")
        #expect(app.controller.config.modelID == "other-model")
        #expect(app.settings.load().modelID == "local-model")
        #expect(app.settings.load().usesRemoteCore)

        app.controller.submitUserRequest("hello")
        await eventually("the request to arrive") { other.submitted == ["hello"] }
        app.controller.applyConfig { $0.modelID = "new" }
        await eventually("the setting to arrive") {
            other.received.contains { if case .changeSettings(let settings) = $0 { settings.modelID == "new" } else { false } }
        }
        #expect(app.settings.load().modelID == "local-model")
    }

    @Test("After a restart, the app goes straight to the machine it is paired with")
    func relaunch() async throws {
        let other = await OtherMachine()
        let app = try MacApp()
        await app.pair(with: other)
        app.controller.closeCore()

        let relaunched = try MacApp(settings: app.settings, vault: app.vault)
        #expect(relaunched.localCores == 0)
        await relaunched.controller.startCore()
        await relaunched.connected()
    }

    @Test("Mistyped and wrong pairing details are explained, and ctrl stays on this Mac")
    func pairingProblems() async throws {
        let other = await OtherMachine()
        let app = try MacApp()
        let code = other.newCode()
        for (address, code, expected) in [
            ("", code, "Enter the address"), (other.address, "123", "looks like"),
            (other.address, code == "0000-0000" ? "1111-1111" : "0000-0000", "not the code"),
        ] {
            #expect(await !app.controller.pair(address: address, code: code))
            #expect(app.controller.pairingError?.contains(expected) == true)
        }
        #expect(!app.controller.usesRemoteCore)
        #expect(app.localCores == 1)
    }

    @Test("A request made without a connection is shown as not sent, and is not sent later")
    func notSent() async throws {
        let other = await OtherMachine()
        let app = try MacApp()
        await app.pair(with: other)
        other.turnOff()
        await app.disconnected()
        #expect(app.controller.statusText.contains("No connection to Other machine"))

        app.controller.submitUserRequest("water the plants")
        #expect(app.panel.contains("Not sent"))
        #expect(app.panel.contains("water the plants"))
        #expect(app.error.contains("Not sent"))

        await other.turnOn()
        await app.connected()
        app.controller.submitUserRequest("second")
        await eventually("the second to arrive") { !other.submitted.isEmpty }
        #expect(other.submitted == ["second"])
    }

    @Test("Esc Esc without a connection says so, and stops the core as soon as it is back")
    func killSwitchIsOwed() async throws {
        let other = await OtherMachine()
        let app = try MacApp()
        await app.pair(with: other)
        await app.controller.stopEverything()
        #expect(other.killSwitches == 1)
        #expect(app.error.isEmpty)

        other.state.isTurnRunning = true
        other.say(.state(other.state))
        await eventually("the task to show") { app.controller.core.isTurnRunning }
        other.turnOff()
        await app.disconnected()
        #expect(app.error.contains("may still be working"))
        await app.controller.stopEverything()
        #expect(app.error.contains("told to stop"))
        #expect(other.killSwitches == 1)

        await other.turnOn()
        await eventually("the kill switch to arrive") { other.killSwitches == 2 }
        #expect(other.connects == 2)
        other.turnOff()
        await app.disconnected()
        await other.turnOn()
        await eventually("another connection") { other.connects == 3 }
        try await Task.sleep(for: .milliseconds(100))
        #expect(other.killSwitches == 2, "it is only owed once")
    }

    @Test("Stopping a task without a connection stops it once the core is back, before anything new")
    func stopIsOwed() async throws {
        let other = await OtherMachine()
        let app = try MacApp()
        await app.pair(with: other)
        other.turnOff()
        await app.disconnected()
        app.controller.stopCurrentTask()
        #expect(app.error.contains("told to stop"))
        await other.turnOn()
        await app.connected()
        app.controller.submitUserRequest("next")
        await eventually("both to arrive") { other.received.count == 2 }
        #expect(other.received == [.stopTask, .submit(text: "next", source: .commandBar)])
    }

    @Test("What was lost along with the connection is recovered: requests are shown, stopping is repeated")
    func recovery() async throws {
        let other = await OtherMachine()
        let app = try MacApp()
        await app.pair(with: other)
        let link = try #require(app.controller.remoteCore)
        other.turnOff()
        await app.disconnected()
        link.onUnconfirmed([.submit(text: "water the plants", source: .commandBar), .stopTask])
        #expect(app.panel.contains("may not have arrived: water the plants"))
        #expect(app.error.contains("told to stop"))
        await other.turnOn()
        await eventually("the stop to arrive") { other.received == [.stopTask] }
    }

    @Test("Pressing stop after Esc Esc does not weaken it")
    func strongestStopWins() async throws {
        let other = await OtherMachine()
        let app = try MacApp()
        await app.pair(with: other)
        other.turnOff()
        await app.disconnected()
        await app.controller.stopEverything()
        app.controller.stopCurrentTask()
        await other.turnOn()
        await eventually("the kill switch to arrive") { other.killSwitches == 1 }
        #expect(!other.received.contains(.stopTask))
    }

    @Test("Speech cut short by the connection is shown, and a restarted core is heard even though it counts from 1 again")
    func speech() async throws {
        let other = await OtherMachine()
        let app = try MacApp()
        await app.pair(with: other)
        other.say(.speak([SpokenLine(id: 7, text: "Dinner is ready."), SpokenLine(id: 8, text: "Come down.")]))
        await eventually("ctrl to be about to speak") { app.controller.speaker.isSpeaking }
        other.turnOff()
        await app.disconnected()
        #expect(app.panel.contains("Dinner is ready. Come down."))
        #expect(!app.controller.speaker.isSpeaking)

        await other.turnOn()
        await app.connected()
        other.say(.speak([SpokenLine(id: 1, text: "Hello again.")]))
        await eventually("ctrl to be about to speak again") { app.controller.speaker.isSpeaking }
        other.say(.speechAudio(id: 1, .failed("no voice")))
        await eventually("the sentence to be handled") { app.panel.contains("Hello again.") }
        #expect(!app.controller.speaker.isSpeaking)
    }

    @Test("A setting changed without a connection changes back")
    func settingsWithoutConnection() async throws {
        let other = await OtherMachine()
        let app = try MacApp()
        await app.pair(with: other)
        other.turnOff()
        await app.disconnected()
        let before = app.controller.config
        app.controller.toggleTTS()
        #expect(app.controller.config == before)
        #expect(app.error.contains("Not changed"))
        app.controller.applyConfig { $0.vadSilenceMs = 1234 }
        #expect(app.settings.load().vadSilenceMs == 1234, "this Mac's own settings can still be changed")
    }

    @Test("Using this Mac never stops a task on another machine")
    func takeover() async throws {
        let other = await OtherMachine()
        other.state.isTurnRunning = true
        let app = try MacApp()
        await app.pair(with: other)
        #expect(app.controller.core.isTurnRunning)
        #expect(!app.controller.inputMonitor.agentBusy())
        #expect(app.controller.inputMonitor.onUserTakeover == nil)
    }

    @Test("Forgetting the other machine goes back to this Mac, with its own settings and memory")
    func forgetting() async throws {
        let other = await OtherMachine()
        let app = try MacApp()
        await app.pair(with: other)
        other.say(.memory(.profile("from the other machine")))
        await eventually("the profile") { app.controller.profileText == "from the other machine" }

        app.controller.forgetPairing()
        #expect(app.localCores == 2)
        #expect(app.controller.linkState == nil)
        #expect(app.controller.pairedCore == nil)
        #expect(app.controller.config.modelID == "local-model")
        #expect(app.controller.profileText.isEmpty)
        #expect(!app.settings.load().usesRemoteCore)
        #expect(app.controller.inputMonitor.onUserTakeover != nil)
        other.say(.memory(.profile("too late")))
        try await Task.sleep(for: .milliseconds(50))
        #expect(app.controller.profileText.isEmpty)
    }

    @Test("Switching back and forth keeps the pairing")
    func switching() async throws {
        let other = await OtherMachine()
        let app = try MacApp()
        await app.pair(with: other)
        app.controller.useRemoteCore(false)
        #expect(app.controller.isCoreConnected)
        #expect(app.controller.pairedCore?.name == "Other machine")
        app.controller.saveProfile("about this Mac")
        app.controller.useRemoteCore(true)
        #expect(app.controller.profileText.isEmpty, "or it could be edited and saved on the other machine")
        await app.connected()
        #expect(other.connects == 2)
    }

    @Test("If the pairing cannot be read, ctrl says so and does not quietly work on this Mac")
    func unreadablePairing() throws {
        let settings = CtrlConfigStore(backing: InMemoryConfigBacking())
        try settings.update { $0.usesRemoteCore = true }
        let app = try MacApp(settings: settings, vault: BrokenVault())
        #expect(app.localCores == 0)
        #expect(app.controller.statusText.contains("the Keychain is locked"))
        app.controller.submitUserRequest("hello")
        #expect(app.panel.contains("Not sent"))
    }
}
