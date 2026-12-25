import CtrlCore
import CtrlInference
import CtrlSystem
import Foundation
import SQLite3
import Testing

@testable import CtrlAgent

/// The one conversation: what is saved of it, what comes back, and what goes when it gets too long.
@Suite("Conversation")
struct ConversationTests {
    /// ctrl on a database that outlives it.
    private final class Lab {
        let store: CtrlStore
        let skills = SkillStore(rootDirectory: FileManager.default.temporaryDirectory.appendingPathComponent("ctrl-talk-\(UUID())"))
        let clock = Clock()

        final class Clock: @unchecked Sendable { var date = Date() }

        init(path: String = ":memory:") throws { store = try CtrlStore(path: path) }
        deinit { try? FileManager.default.removeItem(at: skills.rootDirectory) }

        func start(
            _ model: InferenceBackend, background: BackgroundWork? = nil, prompt: String = "System.",
            tools: [ToolDefinition] = ToolRegistry.tier1Tools, build: String = "one", speaks: Bool = false,
            desktop: FixtureDesktopEnvironment? = nil, contextLimit: Int? = nil
        ) throws -> TurnCoordinator {
            var config = HostSettings()
            config.contextLimit = contextLimit
            config.modelID = "model"
            config.ttsEnabled = speaks
            return try TurnCoordinator(
                inference: model, environment: desktop ?? FixtureDesktopEnvironment(initial: .init(appName: "Notes", bundleID: "com.apple.Notes", elements: [])),
                store: store, skillStore: skills, background: background, config: config, systemPrompt: prompt,
                journalPrompt: "Write your journal since {since}.", tools: tools, limits: AgentLimits(toolWaitSeconds: 0.05), build: build,
                clock: { [clock] in clock.date }
            )
        }

        /// ctrl quits properly.
        func quit(_ agent: TurnCoordinator) async throws {
            try store.setConversationClosed(at: clock.date)
            await agent.shutDown()
        }

        var saved: [ChatMessage] {
            get throws {
                try #require(try store.loadConversation()).messages.map {
                    try JSONDecoder().decode(ChatMessage.self, from: Data($0.json.utf8))
                }
            }
        }
    }

    private static func answer(_ text: String = "Done.", tokens: Int = 0) -> ChatResponse {
        ChatResponse(content: #"{"print":"\#(text)"}"#, finishReason: "stop", usage: TokenUsage(promptTokens: tokens))
    }

    private static func calling(_ name: String, _ arguments: String, thinking: [ThinkingBlock] = []) throws -> ChatResponse {
        ChatResponse(
            content: "", thinkingBlocks: thinking,
            toolCalls: [try .parse(id: UUID().uuidString, name: name, rawArguments: arguments)], finishReason: "tool_calls"
        )
    }

    private static func journal(_ text: String, words: String = "[]", skills: String = "[]") -> ChatResponse {
        ChatResponse(content: #"{"journal":"\#(text)","learned_hotwords":\#(words),"skill_updates":\#(skills)}"#, finishReason: "stop")
    }

    private static func text(_ message: ChatMessage?) -> String {
        switch message {
        case .system(let text), .tool(_, _, let text): text
        case .user(let parts): parts.compactMap { if case .text(let text) = $0 { text } else { nil } }.joined(separator: "\n")
        case .assistant(let content, let calls, _): (content ?? "") + calls.map(\.rawArguments).joined()
        case nil: ""
        }
    }

    // MARK: - Saving

    @Test("Every kind of message comes back exactly as it was saved")
    func coding() throws {
        var call = try ToolCall.parse(id: "c1", name: "open_app", rawArguments: #"{ "app" : "Notes",  "n": 1.0 }"#)
        call.extraContent = .object(["google": .object(["thought_signature": .string("abc")])])
        let messages: [ChatMessage] = [
            .system("You are ctrl."),
            .user([.text("Look: \"é\" </x> \u{2028}"), .imageJPEG(Data([0xFF, 0xD8, 0x00]))]),
            .assistant(content: nil, toolCalls: [call, .parseCapturingError(id: "c2", name: "scroll", rawArguments: #"{"dir"#)],
                       thinkingBlocks: [.thinking(text: "Hm.", signature: "sig"), .redacted(data: "xyz")]),
            .tool(callID: "c1", name: "open_app", content: #"{"ok":true}"#),
            .assistant(content: "", toolCalls: []),
        ]
        let back = try JSONDecoder().decode([ChatMessage].self, from: JSONEncoder().encode(messages))
        #expect(back == messages)
        guard case .assistant(_, let calls, _) = back[2] else {
            Issue.record("not a reply")
            return
        }
        #expect(calls[0].rawArguments == call.rawArguments && calls[1].parseError != nil)
    }

    @Test("After a restart the conversation goes on where it was, word for word")
    func restart() async throws {
        let lab = try Lab()
        let first = try lab.start(ScriptedInferenceBackend([
            try Self.calling("open_app", #"{"app":"Safari"}"#, thinking: [.thinking(text: "It wants Safari.", signature: "")]),
            Self.answer("Opened."),
        ]))
        _ = await first.runTurn(userText: "Open Safari")
        let before = await first.thread
        #expect(try lab.saved == before.messages)
        lab.clock.date += 60
        try await lab.quit(first)

        lab.clock.date += 2 * 3600
        let model = ScriptedInferenceBackend([Self.answer(), Self.answer()])
        let second = try lab.start(model)
        try await second.warmUpThread()
        _ = await second.runTurn(userText: "What did you open?")

        let sent = model.recordedRequests[0]
        #expect(sent[0] == before.systemMessage)
        #expect(Array(sent[1..<(1 + before.messages.count)]) == before.messages)
        #expect(Self.text(sent.last).contains("<restart>") && Self.text(sent.last).contains("for 2h 0min"))
        #expect(!Self.text(sent.last).contains("updated"))
        // What was read to warm up is the start of the next request.
        #expect(Array(model.recordedRequests[1].prefix(sent.count)) == sent)
        #expect(await second.thread.id == before.id)
        #expect(try lab.saved == (await second.thread.messages))
    }

    @Test("Restarts with nothing in between leave one note about all of them")
    func severalRestarts() async throws {
        let lab = try Lab()
        let first = try lab.start(ScriptedInferenceBackend([Self.answer()]))
        _ = await first.runTurn(userText: "Hello")
        let count = await first.thread.messages.count
        try await lab.quit(first)
        for _ in 0..<3 {
            lab.clock.date += 3600
            let next = try lab.start(ScriptedInferenceBackend([]), build: "two")
            try await next.warmUpThread()
            try await lab.quit(next)
        }
        let saved = try lab.saved
        #expect(saved.count == count + 2)
        let note = Self.text(saved[count])
        #expect(note.contains("for 3h 0min") && note.contains("ctrl itself was updated"))
    }

    @Test("A crash in the middle of a request leaves no call without a result, and the model knows what was lost")
    func crash() async throws {
        let lab = try Lab()
        let desktop = FixtureDesktopEnvironment(initial: .init(appName: "Notes", bundleID: "com.apple.Notes", elements: []))
        await desktop.holdCommands(true)
        let first = try lab.start(ScriptedInferenceBackend([try Self.calling("run_command", #"{"command":"make install"}"#)]), desktop: desktop)
        let turn = Task { await first.runTurn(userText: "Install it") }
        for _ in 0..<400 where await desktop.executedActions.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        #expect(try lab.saved.count == 2)

        let model = ScriptedInferenceBackend([Self.answer()])
        let second = try lab.start(model)
        try await second.warmUpThread()
        let sent = model.recordedRequests[0]
        guard case .tool(_, "run_command", let result) = sent[3] else {
            Issue.record("the call has no result")
            return
        }
        #expect(result.contains("Check what it did before you repeat it"))
        let note = Self.text(sent.last)
        #expect(note.contains("stopped without warning") && note.contains("\"Install it\"") && note.contains("Do not take it up again"))

        turn.cancel()
        await desktop.holdCommands(false)
        _ = await turn.value
    }

    @Test("Quitting in the middle of a request is not the user stopping it")
    func quitMidRequest() async throws {
        let lab = try Lab()
        let first = try lab.start(ScriptedInferenceBackend([Self.answer()], delayMs: 5_000))
        let turn = Task { await first.runTurn(userText: "Think hard") }
        for _ in 0..<400 where try lab.store.loadConversation() == nil { try await Task.sleep(for: .milliseconds(5)) }
        try await lab.quit(first)
        #expect(await turn.value.status == .cancelled)

        let model = ScriptedInferenceBackend([Self.answer(), Self.answer()])
        let second = try lab.start(model)
        _ = await second.runTurn(userText: "Hello again")
        let sent = model.recordedRequests[0].map { Self.text($0) }
        #expect(sent.contains { $0.contains("\"Think hard\"") && $0.contains("You were off since") })
        #expect(!sent.contains { $0.contains("The user stopped the request") })
    }

    @Test("Background work that ends with ctrl is reported as lost, and IDs are never used twice")
    func lostWork() async throws {
        let lab = try Lab()
        let desktop = FixtureDesktopEnvironment(initial: .init(
            appName: "Notes", bundleID: "com.apple.Notes", elements: [AXElementInfo(role: "AXButton", title: "Save", x: 0, y: 0, w: 9, h: 9, n: 1)]
        ))
        await desktop.holdCommands(true)
        let first = try lab.start(ScriptedInferenceBackend([
            try Self.calling("run_command", #"{"command":"make test"}"#), Self.answer(),
        ]), background: BackgroundWork(), desktop: desktop)
        _ = await first.runTurn(userText: "Run the tests")
        let used = await desktop.lastIDs
        #expect(used.table > 0)
        try await lab.quit(first)

        let fresh = FixtureDesktopEnvironment(initial: .init(appName: "Notes", bundleID: "com.apple.Notes", elements: []))
        await fresh.holdCommands(true)
        let model = ScriptedInferenceBackend([Self.answer(), try Self.calling("run_command", #"{"command":"make test"}"#), Self.answer()])
        let work = BackgroundWork()
        let second = try lab.start(model, background: work, desktop: fresh)
        try await second.warmUpThread()
        #expect(Self.text(model.recordedRequests[0].last).contains("b1 run_command: make test"))
        #expect(await fresh.lastIDs == used)
        _ = await second.runTurn(userText: "Again")
        #expect(await work.jobs.map(\.id) == ["b2"])
        await work.cancelAll()
        await desktop.holdCommands(false)
        await fresh.holdCommands(false)
    }

    @Test("What a rolled-back request added is gone from the database too")
    func rollback() async throws {
        let lab = try Lab()
        let agent = try lab.start(ScriptedInferenceBackend([Self.answer(), Self.answer("")]))
        _ = await agent.runTurn(userText: "Hello")
        let before = try lab.saved
        _ = await agent.runTurn(userText: "and then she said no", inputSource: .liveVoice)
        let after = try lab.saved
        #expect(Array(after.prefix(before.count)) == before)
        #expect(after.count == before.count + 2)
        #expect(!Self.text(after[before.count]).contains("Frontmost"))
    }

    @Test("A conversation that can't be read is an error, not a new start")
    func unreadable() throws {
        let lab = try Lab()
        try lab.store.saveConversation(state: "{}", from: 0, messages: [], at: Date())
        #expect(throws: (any Error).self) { try lab.start(ScriptedInferenceBackend([])) }
    }

    // MARK: - What Changes on the Way

    @Test("Changes to the profile, skills and speech reach the model once, with the next request")
    func changes() async throws {
        let lab = try Lab()
        try lab.store.saveProfile("Uses Ghostty.")
        _ = try lab.skills.writeSkill(name: "habits", description: "Habits.", category: .preference, body: "- Be brief.")
        let model = ScriptedInferenceBackend([Self.answer(), ChatResponse(content: #"{"speak":"Yes.","print":""}"#, finishReason: "stop"),
                                              ChatResponse(content: #"{"speak":"Yes.","print":""}"#, finishReason: "stop")])
        let agent = try lab.start(model)
        _ = await agent.runTurn(userText: "One")
        #expect(!Self.text(model.recordedRequests[0].last).contains("<changes>"))
        let system = await agent.thread.systemMessage

        try lab.store.saveProfile("Uses iTerm.")
        _ = try lab.skills.writeSkill(name: "habits", description: "Habits.", category: .preference, body: "- Be thorough.")
        _ = try lab.skills.writeSkill(name: "slack", description: "Slack tips.", category: .app, body: "- Press Return.")
        var config = await agent.config
        config.ttsEnabled = true
        await agent.updateConfig(config)
        let result = await agent.runTurn(userText: "Two")
        #expect(result.speakText == "Yes.")
        let told = Self.text(model.recordedRequests[1].last)
        #expect(told.contains("Uses iTerm.") && told.contains("Be thorough.") && told.contains("`slack`") && told.contains("Speech output is **ON**"))
        #expect(!told.contains("Press Return"))

        _ = await agent.runTurn(userText: "Three")
        #expect(!Self.text(model.recordedRequests[2].last).contains("<changes>"))
        #expect(await agent.thread.systemMessage == system)
    }

    @Test("An update that changes the tools rewrites the first part, and says which came and went")
    func updated() async throws {
        let lab = try Lab()
        let some = ToolRegistry.tier1Tools.filter { $0.name != "watch" }
        let first = try lab.start(ScriptedInferenceBackend([Self.answer()]), tools: some)
        _ = await first.runTurn(userText: "Hello")
        try await lab.quit(first)

        let model = ScriptedInferenceBackend([])
        let second = try lab.start(model, prompt: "New system.", tools: ToolRegistry.tier1Tools.filter { $0.name != "pause" }, build: "two")
        try await second.warmUpThread()
        #expect(Self.text(model.recordedRequests[0].first).hasPrefix("New system."))
        let note = Self.text(model.recordedRequests[0].last)
        #expect(note.contains("New tools: watch.") && note.contains("Tools that are gone: pause."))
        #expect(Self.text(model.recordedRequests[0][1]).contains("Hello"))
    }

    @Test("Another model takes over in the middle of a request, without what only the first one can read")
    func modelSwap() async throws {
        let lab = try Lab()
        let agent = try lab.start(ScriptedInferenceBackend([
            try Self.calling("open_app", #"{"app":"Safari"}"#, thinking: [.thinking(text: "Safari.", signature: "signed")]),
            Self.answer("From the first."),
        ], delayMs: 60))
        let turn = Task { await agent.runTurn(userText: "Open Safari") }
        for _ in 0..<400 where await agent.thread.messages.count < 3 { try await Task.sleep(for: .milliseconds(2)) }

        let other = ScriptedInferenceBackend([Self.answer("From the second.")])
        var config = await agent.config
        config.modelID = "other"
        await agent.use(other, config: config)
        let result = await turn.value
        #expect(result.status == .completed)
        #expect(result.printText == "From the second.")
        #expect(other.recordedOptions.map(\.model) == ["other"])
        let replies = other.recordedRequests[0].compactMap { if case .assistant(_, let calls, let thinking) = $0 { (calls, thinking) } else { nil } }
        #expect(replies.count == 1 && replies[0].0.count == 1 && replies[0].1.isEmpty)
        #expect(try lab.saved == (await agent.thread.messages))
    }

    // MARK: - The Journal

    @Test("The journal is written with the same tools and thinking, keeps what was learned, and leaves the conversation alone")
    func writesJournal() async throws {
        let lab = try Lab()
        let model = ScriptedInferenceBackend([
            Self.answer("Checked."),
            ChatResponse(content: """
            ```json
            {"journal": "Fixed the sfnx prefill stall on GPU 2.", "learned_hotwords": [{"term": "sfnx", "heard_as": "spin x"}],
             "skill_updates": [{"name": "Ghostty", "description": "Terminal.", "category": "app", "bundle_ids": "com.mitchellh.ghostty", "notes": "Prefer it"},
                               {"bad_entry_without_name": true}]}
            ```
            """, finishReason: "stop"),
            Self.answer(),
        ])
        let agent = try lab.start(model)
        _ = await agent.runTurn(userText: "Check the stall")
        let before = await agent.thread.messages

        let tidied = try #require(try await agent.tidyUp())
        #expect(tidied.hotwords == 1 && tidied.skills == 1 && tidied.problems.count == 1 && !tidied.trimmed)
        #expect(await agent.thread.messages == before)
        #expect(try lab.store.journal().map(\.text) == ["Fixed the sfnx prefill stall on GPU 2."])
        #expect(try lab.store.searchJournal("GPU stalls", limit: 5).count == 1)
        #expect(try lab.store.rankedHotwords(limit: 5).map(\.term) == ["sfnx"])
        #expect(try lab.skills.readSkill(name: "ghostty").metadata.bundleIDs == ["com.mitchellh.ghostty"])

        #expect(model.recordedTools[1] == model.recordedTools[0])
        #expect(model.recordedOptions[1].enableThinking && model.recordedOptions[0].enableThinking)
        #expect(model.recordedOptions[1].maxTokens == nil)
        #expect(Self.text(model.recordedRequests[1].last).contains("Write your journal since 20"))
        #expect(try await agent.tidyUp() == nil, "nothing happened since")

        // The model wrote it outside the conversation, so it has to be told.
        _ = await agent.runTurn(userText: "Next")
        #expect(Self.text(model.recordedRequests[2].last).contains("`ghostty`"))
    }

    @Test("The model corrects a journal that can't be used, and one that still can't be is reported and written again next time")
    func badJournal() async throws {
        let lab = try Lab()
        let broken = #"{"journal": "Said hi." "learned_hotwords": []}"#
        let bad = ChatResponse(content: broken, finishReason: "stop")
        let call = try Self.calling("windows", #"{"action":"list"}"#)
        let model = ScriptedInferenceBackend([Self.answer(), bad, Self.journal("Said hi."), Self.answer(), bad, call, Self.journal("Said hi again.")])
        let agent = try lab.start(model)
        _ = await agent.runTurn(userText: "Hi")
        #expect(try await agent.tidyUp()?.entry?.text == "Said hi.")
        let sent = model.recordedRequests[2]
        #expect(Self.text(sent[sent.count - 2]).contains(broken) && Self.text(sent.last).contains("valid JSON"))
        #expect(await !agent.thread.messages.contains { Self.text($0).contains(broken) })

        _ = await agent.runTurn(userText: "Hi again")
        await #expect(throws: JournalError.self) { try await agent.tidyUp() }
        #expect(try lab.store.journal().count == 1)
        #expect(try await agent.tidyUp()?.entry?.text == "Said hi again.")
    }

    @Test("The journal corrects only skills it was shown whole, and keeps notes that could not be saved")
    func journalSkills() async throws {
        let lab = try Lab()
        let long = (1...400).map { "- Preference number \($0)." }.joined(separator: "\n")
        _ = try lab.skills.writeSkill(name: "habits", description: "Habits.", category: .preference, body: long)
        _ = try lab.skills.writeSkill(name: "deploys", description: "Deploys.", category: .workflow, body: "- Tag first.")
        _ = try lab.skills.writeSkill(name: "releases", description: "Releases.", category: .workflow, body: "- Write notes.")
        let apps = lab.skills.rootDirectory.appendingPathComponent("apps", isDirectory: true)
        try FileManager.default.createDirectory(at: apps, withIntermediateDirectories: true)
        try "not valid frontmatter".write(to: apps.appendingPathComponent("broken-app.md"), atomically: true, encoding: .utf8)

        let model = ScriptedInferenceBackend([Self.answer(), Self.journal("Talked.", skills: """
        [{"name":"habits","description":"","category":"preference","content":"- Reply in French."},
         {"name":"deploys","description":"Deploys.","content":"- Something else entirely."},
         {"name":"releases","description":"Releases.","content":"- Something else entirely.","notes":["Announce them."]},
         {"name":"broken-app","description":"Broken.","category":"app","notes":"Remember this"}]
        """)])
        let agent = try lab.start(model)
        #expect(Self.text(await agent.thread.systemMessage).contains("- Preference number 400."), "every preference is always in force")
        _ = await agent.runTurn(userText: "hello", captureAX: false)
        let tidied = try #require(try await agent.tidyUp())

        let asked = Self.text(model.recordedRequests[1].last)
        #expect(asked.contains("- Preference number 400.") && !asked.contains("Tag first."))
        #expect(try lab.skills.readSkill(name: "habits").body == "- Reply in French.")
        #expect(try lab.skills.readSkill(name: "deploys").body == "- Tag first.")
        let releases = try lab.skills.readSkill(name: "releases").body
        #expect(releases.contains("Write notes.") && releases.contains("Announce them."))
        #expect(tidied.unsavedSkills.count == 2)
        #expect(tidied.entry?.text.contains("Remember this") == true)
    }

    @Test("Esc Esc ends a wait for the running request")
    func waitingEnds() async throws {
        let lab = try Lab()
        let agent = try lab.start(ScriptedInferenceBackend([Self.answer()], delayMs: 5_000))
        let turn = Task { await agent.runTurn(userText: "Slow") }
        for _ in 0..<400 where try lab.store.loadConversation() == nil { try await Task.sleep(for: .milliseconds(5)) }
        let tidying = Task { try await agent.tidyUp() }
        try await Task.sleep(for: .milliseconds(30))
        await agent.cancelAllTurns()
        _ = await turn.value
        await #expect(throws: CancellationError.self) { try await tidying.value }
    }

    // MARK: - Trimming

    @Test("When it gets too long, the journal takes the place of the oldest part, and the rest stays word for word")
    func trims() async throws {
        let lab = try Lab()
        let long = String(repeating: "word ", count: 400)
        let model = ScriptedInferenceBackend(
            [Self.answer("One. \(long)", tokens: 700), Self.answer("Two. \(long)", tokens: 1_400), Self.journal("Did one and two."), Self.answer("Three. \(long)", tokens: 2_100),
             Self.answer("Four.", tokens: 1_100), Self.answer("Five.")]
        )
        let agent = try lab.start(model, prompt: "S.", tools: [], contextLimit: 2_500)
        _ = await agent.runTurn(userText: "First")
        _ = await agent.runTurn(userText: "Second")
        #expect(try await agent.tidyUp()?.entry != nil)
        try lab.store.saveProfile("New profile.")
        _ = await agent.runTurn(userText: "Third")
        let before = await agent.thread.messages
        _ = await agent.runTurn(userText: "Fourth")

        let sent = model.recordedRequests[4]
        #expect(Self.text(sent[0]).contains("New profile."), "the first part is written anew")
        #expect(Self.text(sent[1]).contains("<journal>") && Self.text(sent[1]).contains("Did one and two."))
        #expect(!sent.contains { Self.text($0).contains("One. ") })
        #expect(sent.count > 4)
        let kept = Array(sent[3..<(sent.count - 1)])
        #expect(kept == Array(before.suffix(kept.count)))
        #expect(kept.contains { Self.text($0).contains("Third") } && Self.text(sent.last).contains("Fourth"))
        #expect(try lab.saved == (await agent.thread.messages))

        try await lab.quit(agent)
        let second = try lab.start(ScriptedInferenceBackend([]), prompt: "S.", tools: [])
        #expect(await second.thread.messages == (await agent.thread.messages))
    }

    @Test("Before it gets too long in front of the user, it is trimmed while they are away")
    func trimsWhenIdle() async throws {
        let lab = try Lab()
        let long = String(repeating: "word ", count: 400)
        let model = ScriptedInferenceBackend([Self.answer("One. \(long)", tokens: 900), Self.answer("Two. \(long)", tokens: 1_800), Self.journal("Did both."), Self.answer(tokens: 900)])
        let agent = try lab.start(model, prompt: "S.", tools: [], contextLimit: 2_500)
        _ = await agent.runTurn(userText: "First")
        _ = await agent.runTurn(userText: "Second")
        let tidied = try #require(try await agent.tidyUp())
        #expect(tidied.trimmed)
        #expect(model.recordedRequests.count == 4, "the model reads it again right away")
        #expect(!(await agent.thread.messages).contains { Self.text($0).contains("One. ") })
    }

    @Test("The limit is what the settings say, up to what the model can read; without either, only the server says when it is too long",
          arguments: [(8_000, nil, 8_000), (nil, 10_000, 10_000), (8_000, 10_000, 8_000), (20_000, 10_000, 10_000), (nil, nil, nil)] as [(Int?, Int?, Int?)])
    func limit(setting: Int?, window: Int?, limit: Int?) async throws {
        let agent = try Lab().start(ScriptedInferenceBackend([]), prompt: "S.", tools: [], contextLimit: setting)
        await agent.setContextWindow(window)
        #expect(await agent.roomForConversation == limit.map { $0 / 5 * 4 })
    }

    @Test("A new limit counts from the next request on")
    func newLimit() async throws {
        let lab = try Lab()
        let long = String(repeating: "word ", count: 400)
        let model = ScriptedInferenceBackend([
            Self.answer("One. \(long)", tokens: 900), Self.answer("Two. \(long)", tokens: 1_800), Self.journal("Did both."), Self.answer("Three.", tokens: 1_900), Self.answer("Four.", tokens: 1_000),
        ])
        let agent = try lab.start(model, prompt: "S.", tools: [])
        _ = await agent.runTurn(userText: "First")
        _ = await agent.runTurn(userText: "Second")
        #expect(try await agent.tidyUp()?.trimmed == false)
        _ = await agent.runTurn(userText: "Third")
        #expect(await agent.conversationTokens >= 1_900)
        #expect(await agent.thread.messages.contains { Self.text($0).contains("One. ") })

        var config = await agent.config
        config.contextLimit = 2_000
        await agent.updateConfig(config)
        _ = await agent.runTurn(userText: "Fourth")
        #expect(!(await agent.thread.messages).contains { Self.text($0).contains("One. ") })
        #expect(Self.text(await agent.thread.messages.first).contains("Did both."))
    }

    @Test("Only the newest journal entries stand at the start, and it says where the older ones are")
    func journalInFront() throws {
        var thread = ThreadSession(systemPrompt: "S.")
        let entries = (1...5).map { JournalEntry(id: Int64($0), startedAt: Double($0) * 86_400, endedAt: Double($0) * 86_400 + 60, text: "Day \($0). \(String(repeating: "x", count: 100)) </journal>") }
        thread.putInFront(entries, room: 250, at: 0)
        let text = Self.text(thread.messages.first)
        #expect(!text.contains("Day 3") && text.contains("Day 4") && text.contains("Day 5"))
        #expect(text.contains("`search_history` finds it"))
        #expect(text.components(separatedBy: "</journal>").count == 2)
        #expect(thread.messages.count == 2 && thread.header.front == 2 && thread.header.journaled == 2)
    }

    @Test("A journal in front that a lowered limit has no room for gets shorter, and trimming ends when there is nothing left to gain")
    func shorterFront() throws {
        var thread = ThreadSession(systemPrompt: "S.")
        let entries = (1...5).map { JournalEntry(id: Int64($0), startedAt: Double($0) * 86_400, endedAt: Double($0) * 86_400 + 60, text: "Day \($0). \(String(repeating: "x", count: 1_000))") }
        thread.putInFront(entries, room: 10_000, at: 0)
        thread.appendUserTurn([UserWords("Latest request", source: .commandBar)], observation: nil)
        #expect(Self.text(thread.messages.first).contains("Day 1."))

        #expect(thread.trim(to: 0, journalRoom: 2_500) { _ in entries })
        let front = Self.text(thread.messages.first)
        #expect(!front.contains("Day 3.") && front.contains("Day 4.") && front.contains("Day 5."))
        #expect(thread.messages.count == 3 && Self.text(thread.messages.last).contains("Latest request"))

        #expect(thread.trim(to: 0, journalRoom: 100) { _ in entries })
        #expect(Self.text(thread.messages.first).contains("Day 5."))
        let least = thread.messages
        #expect(!thread.trim(to: 0, journalRoom: 100) { _ in entries })
        #expect(thread.messages == least)
    }

    // MARK: - Looking Back

    @Test("The history finds words and days, reads on from a result, and leaves out the request that asks")
    func searchHistory() async throws {
        let lab = try Lab()
        func add(_ role: String, _ content: String, _ at: Double, calls: String? = nil) throws {
            try lab.store.appendTurn(StoredTurnRecord(threadID: "old", role: role, content: content, toolCallsJSON: calls, createdAt: at))
        }
        let day = try #require(ISO8601DateFormatter().date(from: "2026-12-22T12:00:00Z")).timeIntervalSince1970
        try add("user", "Time: 2026-12-22 12:00 | Frontmost: Ghostty\n\nAX e1 (Ghostty)\n#1 Button \"Close\"\n\nUser: Debug the KV cache stall", day)
        try add("assistant", "Found the prefix mismatch in prefill.cu.", day + 5)
        try add("user", "User: Compare Qwen4 and Claude", day + 2 * 86_400)
        try lab.store.addJournalEntry("Compared two models for the user.", from: day + 2 * 86_400, to: day + 2 * 86_400 + 60)

        let model = ScriptedInferenceBackend([
            ChatResponse(content: "", toolCalls: try [
                #"{"query":"cache stalls"}"#, #"{"query":"zyxwvut Qwen4"}"#, #"{"from":"2026-12-24","to":"2026-12-24"}"#, #"{"read":"m2"}"#,
                #"{"query":"zyxwvut"}"#, #"{"from":"yesterday"}"#, #"{"read":"m99"}"#,
            ].enumerated().map { try ToolCall.parse(id: "h\($0)", name: "search_history", rawArguments: $1) }, finishReason: "tool_calls"),
            Self.answer(),
        ])
        let agent = try lab.start(model)
        let result = await agent.runTurn(userText: "What about the cache stall and zyxwvut?")
        #expect(result.toolInvocations.map(\.ok) == [true, true, true, true, true, false, false])
        let found = await agent.thread.messages.compactMap { if case .tool(_, _, let content) = $0 { content } else { nil } }
        #expect(found[0].contains("Debug the KV cache stall") && !found[0].contains("What about") && !found[0].contains("Close"))
        #expect(found[1].contains("Compare Qwen4"))
        #expect(found[2].contains("Compared two models") && !found[2].contains("KV cache"))
        #expect(found[3].contains("Debug the KV cache stall") && found[3].contains("prefill.cu"), "from the request it belongs to")
        #expect(found[4].contains("Nothing found"))
        #expect(found[5].contains("2026-12-24"), "it says what a date looks like")
    }

    @Test("The record says what ctrl did, not only what it said")
    func recordsCalls() async throws {
        let lab = try Lab()
        let agent = try lab.start(ScriptedInferenceBackend([try Self.calling("open_app", #"{"app":"Safari"}"#), Self.answer()]))
        _ = await agent.runTurn(userText: "Go")
        #expect(try lab.store.recall("safari", limit: 5).contains { $0.who == "ctrl" && $0.text.contains("open_app") })
    }

    // MARK: - From Earlier Versions

    @Test("An older database keeps everything: a copy of itself, its summaries as the first journal entries, and its record")
    func migration() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ctrl-mig-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.appendingPathComponent("ctrl.sqlite").path

        var old: OpaquePointer?
        #expect(sqlite3_open(path, &old) == SQLITE_OK)
        #expect(sqlite3_exec(old, """
        CREATE TABLE profile (id INTEGER PRIMARY KEY CHECK (id = 1), text TEXT NOT NULL, updated_at REAL NOT NULL);
        CREATE TABLE app_rules (id INTEGER PRIMARY KEY AUTOINCREMENT, bundle_id TEXT, rule_text TEXT NOT NULL, created_at REAL NOT NULL);
        CREATE TABLE threads (id TEXT PRIMARY KEY, created_at REAL NOT NULL, updated_at REAL NOT NULL, summary TEXT);
        CREATE TABLE turns (id INTEGER PRIMARY KEY AUTOINCREMENT, thread_id TEXT NOT NULL, role TEXT NOT NULL, content TEXT, tool_calls_json TEXT, tool_call_id TEXT, tool_name TEXT, created_at REAL NOT NULL);
        CREATE TABLE hotwords (term TEXT PRIMARY KEY COLLATE NOCASE, source TEXT NOT NULL, hits INTEGER NOT NULL DEFAULT 1, last_seen REAL NOT NULL, pinned INTEGER NOT NULL DEFAULT 0);
        CREATE VIRTUAL TABLE history_fts USING fts5(summary, apps, tags, created_at UNINDEXED);
        CREATE TABLE traces (id TEXT PRIMARY KEY, thread_id TEXT NOT NULL, user_text TEXT NOT NULL, front_app TEXT, prompt_tokens INTEGER NOT NULL DEFAULT 0, cached_tokens INTEGER NOT NULL DEFAULT 0, completion_tokens INTEGER NOT NULL DEFAULT 0, ttft_ms REAL, total_ms REAL NOT NULL DEFAULT 0, tool_calls_count INTEGER NOT NULL DEFAULT 0, status TEXT NOT NULL, error TEXT, detail_json TEXT, created_at REAL NOT NULL);
        INSERT INTO threads(id, created_at, updated_at, summary) VALUES('thr_old', 1000.0, 1000.0, NULL);
        INSERT INTO turns(thread_id, role, content, created_at) VALUES('thr_old', 'user', 'User: Check GPU memory', 2500.0);
        INSERT INTO traces(id, thread_id, user_text, front_app, status, created_at) VALUES('tr_1', 'thr_old', 'Check GPU memory', 'Ghostty', 'completed', 2500.0);
        INSERT INTO history_fts(summary, apps, tags, created_at) VALUES('Tuned the legacy scroller', 'Safari', 'legacy', 1500.0);
        PRAGMA user_version = 1;
        """, nil, nil, nil) == SQLITE_OK)
        sqlite3_close(old)

        let lab = try Lab(path: path)
        #expect(try lab.store.readUserVersion() == CtrlStore.currentSchemaVersion)
        let entries = try lab.store.journal()
        #expect(entries.map(\.endedAt) == [1500, 2500])
        #expect(entries[0].text.contains("Tuned the legacy scroller") && entries[1].text.contains("Check GPU memory"))
        #expect(try lab.store.recall("gpu", limit: 5).map(\.ref).sorted() == ["j2", "m1"])

        let copies = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.contains("-v1-") }
        #expect(copies.count == 1)
        var copy: OpaquePointer?
        #expect(sqlite3_open(folder.appendingPathComponent(try #require(copies.first)).path, &copy) == SQLITE_OK)
        defer { sqlite3_close(copy) }
        #expect(sqlite3_exec(copy, "SELECT summary FROM history_fts", nil, nil, nil) == SQLITE_OK)

        // A new conversation begins with them.
        let agent = try lab.start(ScriptedInferenceBackend([]))
        #expect(Self.text(await agent.thread.messages.first).contains("Check GPU memory"))
        #expect(try CtrlStore(path: path).journal().count == 2, "opening it again adds nothing")
    }
}
