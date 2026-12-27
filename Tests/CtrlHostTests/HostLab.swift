import CtrlAgent
import CtrlCore
import CtrlInference
import CtrlLink
import CtrlSystem
import Foundation
import Testing

@testable import CtrlHost

/// A model that answers from a script, and can be held so a test decides when a turn ends.
final class FakeModel: InferenceClient, InferenceBackend, @unchecked Sendable {
    private let lock = NSLock()
    let speechIsOn: Bool
    private var _held = false
    private var _holdFrom = Int.max
    private var _replies: [(content: String, calls: [ToolCall])] = []
    private var _requests: [String] = []
    private var _models: Result<[ModelInfo], InferenceError> = .success([])

    init(speechIsOn: Bool) { self.speechIsOn = speechIsOn }

    var held: Bool {
        get { lock.withLock { _held } }
        set { lock.withLock { _held = newValue } }
    }

    /// Holds the replies to this request and later ones, counted from 1.
    var holdFrom: Int {
        get { lock.withLock { _holdFrom } }
        set { lock.withLock { _holdFrom = newValue } }
    }

    var models: Result<[ModelInfo], InferenceError> {
        get { lock.withLock { _models } }
        set { lock.withLock { _models = newValue } }
    }

    /// The last message of every request, which is where the user's words are.
    var requests: [String] { lock.withLock { _requests } }

    func reply(speak: String? = nil, print: String = "Done.") {
        lock.withLock { _replies.append((Self.json(speak: speak, print: print), [])) }
    }

    func run(_ commands: String...) {
        let calls = commands.map { command in
            let arguments = String(decoding: try! JSONEncoder().encode(["command": command]), as: UTF8.self)
            return try! ToolCall.parse(id: UUID().uuidString, name: "run_command", rawArguments: arguments)
        }
        lock.withLock { _replies.append(("", calls)) }
    }

    func journal(_ text: String) {
        lock.withLock { _replies.append((#"{"journal":"\#(text)","learned_hotwords":[],"skill_updates":[]}"#, [])) }
    }

    /// ctrl rejects a reply with a "speak" field while speech is off.
    private static func json(speak: String?, print: String) -> String {
        String(decoding: try! JSONEncoder().encode(["speak": speak, "print": print].compactMapValues { $0 }), as: UTF8.self)
    }

    func listModels(timeoutSeconds: TimeInterval) async throws -> [ModelInfo] { try models.get() }

    func streamChat(
        messages: [ChatMessage],
        tools: [ToolDefinition],
        options: ChatRequestOptions
    ) -> AsyncThrowingStream<ChatStreamEvent, Error> {
        let (number, (content, calls)) = lock.withLock {
            _requests.append(messages.last.map { "\($0)" } ?? "")
            return (
                _requests.count,
                _replies.isEmpty ? (Self.json(speak: speechIsOn ? "" : nil, print: "Done."), []) : _replies.removeFirst()
            )
        }
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    while self.held || number >= self.holdFrom { try await Task.sleep(for: .milliseconds(2)) }
                    let response = ChatResponse(
                        content: content, toolCalls: calls, finishReason: calls.isEmpty ? "stop" : "tool_calls",
                        usage: TokenUsage(promptTokens: 10, completionTokens: 2, totalTokens: 12, cachedTokens: 0),
                        ttftMs: 5, totalMs: 10
                    )
                    continuation.yield(.completed(response))
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

final class FakePresence: UserPresence, @unchecked Sendable {
    var idleSeconds = Double.infinity
}

/// Says each sentence as its own text, unless the sentence is "Broken." Can be held like `FakeModel`.
final class FakeVoice: SpeechEngine, @unchecked Sendable {
    struct Failure: Error {}
    private let lock = NSLock()
    private var _held = false
    private var _said: [String] = []
    var held: Bool {
        get { lock.withLock { _held } }
        set { lock.withLock { _held = newValue } }
    }
    var said: [String] { lock.withLock { _said } }

    func prepare() async throws {}
    func unload() async {}
    func synthesize(_ text: String, config: HostSettings) async throws -> Data {
        lock.withLock { _said.append(text) }
        // Like the real voice, keeps going when its caller is cancelled.
        while held { await Task.detached { try? await Task.sleep(for: .milliseconds(2)) }.value }
        if text == "Broken." { throw Failure() }
        return Data(text.utf8)
    }
}

/// A core with everything around it faked, and a client that records what it is told.
/// Every message in both directions goes through JSON, as it would over a network.
@MainActor
final class HostLab {
    let model: FakeModel
    let presence = FakePresence()
    let voice = FakeVoice()
    let desktop = FixtureDesktopEnvironment(initial: .init(appName: "Notes", bundleID: "com.apple.Notes", elements: []))
    let secrets = InMemorySecretStore()
    let host: AgentHost
    let folder: URL
    private(set) var received: [HostMessage] = []
    private(set) var wireText = ""
    private(set) var saved: [HostSettings] = []
    private var replies: [UUID: HostReply] = [:]
    /// Plays each sentence as soon as its audio arrives. Turn off to leave ctrl talking.
    var playsSpeech = true
    private var lastExpected = 0
    private let front = Front()

    private final class Front { var app: FrontmostAppInfo? = FrontmostAppInfo(name: "Notes", bundleID: "com.apple.Notes", pid: 1) }
    private final class Saved { var add: (HostSettings) -> Void = { _ in } }
    final class Clock: @unchecked Sendable { var date = Date() }
    let clock = Clock()
    /// macOS's side of starting at login: what it was asked, and why it refuses.
    final class LoginItems { var asked: [Bool] = []; var refusal: String? }
    let loginItems = LoginItems()

    /// - Parameter store: The database of an earlier lab, for a core that is started again.
    init(store: CtrlStore? = nil, tidyUpSeconds: Double = 180, _ change: (inout HostSettings) -> Void = { _ in }) throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("ctrl-host-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var settings = HostSettings()
        settings.serverBaseURL = URL(string: "http://localhost:8080/v1")!
        settings.modelID = "test-model"
        settings.ttsEnabled = false
        change(&settings)
        model = FakeModel(speechIsOn: settings.ttsEnabled)

        let store = try store ?? CtrlStore(path: ":memory:")
        let sink = Saved()
        host = AgentHost(settings: settings, services: HostServices(
            openStore: { store },
            skillStore: SkillStore(rootDirectory: folder.appendingPathComponent("skills")),
            builtInSkills: nil,
            replyLog: ReplyLogWriter(fileURL: folder.appendingPathComponent("replies.md"), enabled: true),
            secretStore: secrets,
            inventory: SystemInventory(
                osVersion: "27.3", hostName: "vm", displays: [], installedApps: ["Ghostty"], projects: ["sfnx"], defaultBrowser: nil
            ),
            engines: [.paradee: voice],
            presence: presence,
            systemPrompt: { "You are ctrl." },
            journalPrompt: { "Write your journal." },
            makeModel: { [model] _, _ in model },
            makeDesktop: { [desktop] _ in desktop },
            frontmostApp: { [front] in front.app },
            permissions: { (accessibility: true, screenRecording: false) },
            askForScreenRecording: {},
            startAtLogin: { [loginItems] on in
                loginItems.asked.append(on)
                return loginItems.refusal
            },
            openFile: { _ in },
            saveSettings: { sink.add($0) },
            now: { [clock] in clock.date },
            followUpPollSeconds: 0.01,
            tidyUpSeconds: tidyUpSeconds,
            toolWaitSeconds: 0.05
        ))
        sink.add = { [weak self] in self?.saved.append($0) }
        host.attach { [weak self] in self?.take($0) }
        received.removeAll()
    }

    deinit { try? FileManager.default.removeItem(at: folder) }

    /// Connects again as a client that remembers nothing.
    func reattach() {
        received.removeAll()
        host.attach { [weak self] in self?.take($0) }
    }

    func bringToFront(_ name: String, _ bundleID: String) {
        front.app = FrontmostAppInfo(name: name, bundleID: bundleID, pid: 2)
    }

    func send(_ message: ClientMessage) {
        host.receive(try! JSONDecoder().decode(ClientMessage.self, from: JSONEncoder().encode(message)))
    }

    func type(_ text: String) { send(.submit(text: text, source: .commandBar)) }

    func request(_ request: HostRequest) async -> HostReply? {
        let id = UUID()
        send(.request(id: id, request))
        await eventually("a reply to \(request)") { self.replies[id] != nil }
        return replies[id]
    }

    private func take(_ message: HostMessage) {
        let data = try! JSONEncoder().encode(message)
        wireText += String(decoding: data, as: UTF8.self)
        let message = try! JSONDecoder().decode(HostMessage.self, from: data)
        received.append(message)
        switch message {
        case .reply(let id, let reply): replies[id] = reply
        case .speechAudio(let id, _) where playsSpeech: send(.speechEnded(through: id, heard: Double(id)))
        case .stopSpeaking(let id): send(.speechEnded(through: id, heard: 0))
        default: break
        }
    }

    // MARK: What the client was told

    var state: HostState { host.state }

    var outcomes: [TurnOutcome] {
        received.compactMap { if case .turnEnded(let outcome) = $0 { outcome } else { nil } }
    }

    var answers: [Answer] {
        outcomes.compactMap { if case .answered(let answer) = $0 { answer } else { nil } }
    }

    /// What each turn that ended with an answer was asked.
    var answered: [String] { answers.map(\.prompt) }

    var notices: [Notice] {
        received.compactMap { if case .notice(let notice) = $0 { notice } else { nil } }
    }

    var flashes: [String] {
        received.compactMap { if case .flash(let flash) = $0 { flash.text } else { nil } }
    }

    var clips: [String] {
        received.compactMap {
            if case .speechAudio(_, .clip(let wav, _)) = $0 { String(decoding: wav, as: UTF8.self) } else { nil }
        }
    }

    var started: [String] {
        received.compactMap { if case .turnStarted(let status) = $0 { status } else { nil } }
    }

    /// Waits until nothing is running or waiting.
    func settle() async {
        await eventually("the core to settle") { !self.state.isTurnRunning && self.state.queuedPreview.isEmpty }
    }
}

@MainActor
func eventually(
    _ what: String,
    sourceLocation: SourceLocation = #_sourceLocation,
    _ condition: () -> Bool
) async {
    for _ in 0..<600 {
        if condition() { return }
        try? await Task.sleep(for: .milliseconds(5))
    }
    Issue.record("Timed out waiting for \(what)", sourceLocation: sourceLocation)
}
