import CryptoKit
import CtrlCore
import CtrlInference
import CtrlSystem
import Foundation

/// The last `e` and `s` numbers handed out. Later ones go on from here, so that an ID in the conversation never comes to
/// mean something else.
public struct DesktopIDs: Codable, Equatable, Sendable {
    public var table = 0
    public var shot = 0

    public init(table: Int = 0, shot: Int = 0) {
        self.table = table
        self.shot = shot
    }
}

/// Everything a restarted ctrl needs to go on with the conversation, besides the messages.
struct ConversationState: Codable, Sendable {
    var thread: ThreadSession.Header
    /// Identifies the instructions and tools the model was given.
    var instructions: String
    var tools: [String]
    var build: String
    var absence: Absence?
    var ids: DesktopIDs
    var backgroundID: Int
    var backgroundWork: [String]
    /// The request being worked on.
    var request: String?
    var stoppedRequest: Bool
    var readSkills: [String: String]
    var touchedApps: Set<String>
    var requestsSinceJournal: Int
    var promptTokens: Int
    var bytesPerToken: Double
}

/// Another model took over while this one was being asked.
public struct ModelReplaced: Error {}

extension TurnCoordinator {
    // MARK: - Saving and Resuming

    static func fingerprint(prompt: String, tools: [ToolDefinition]) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let toolText = (try? encoder.encode(tools.map { $0.toJSONValue() })) ?? Data()
        return SHA256.hash(data: Data(prompt.utf8) + toolText).map { String(format: "%02x", $0) }.joined()
    }

    static func currentStanding(store: CtrlStore, skills: SkillStore, inventory: SystemInventory?, speaks: Bool) throws -> Standing {
        let known = skills.loadZone1Context()
        return Standing(
            profile: try store.loadProfile(), machine: inventory?.formattedPromptBlock() ?? "",
            rules: try store.listAppRules(globalOnly: true).map(\.ruleText),
            preferences: known.inlinePreferences, skills: known.indexedSkills, speaks: speaks
        )
    }

    func currentStanding() throws -> Standing {
        try Self.currentStanding(store: store, skills: skillStore, inventory: inventory, speaks: config.ttsEnabled)
    }

    /// Tells the model that ctrl was away, before anything else happens. Call this only while holding the turn slot.
    func wakeUp() async {
        guard let resumed else { return }
        self.resumed = nil
        await environment.continueIDs(after: resumed.ids)
        await background?.continueIDs(after: resumed.backgroundID)
        thread.answerOpenCalls(encodeToolJSON([
            "ok": .bool(false), "error": .string("restarted"),
            "detail": .string("ctrl restarted before this finished. Check what it did before you repeat it."),
        ]))
        let watches = await watchManager.listWatches().map { "\($0.id): \($0.label)" }
        if let absence { thread.appendNote(absence.text(now: clock(), watches: watches), at: clock()) }
        do {
            try store.setConversationClosed(at: nil)
        } catch {
            CtrlLogger.shared.error("thread", "Could not note that ctrl is running again: \(error)")
        }
        await save()
    }

    /// Writes down whatever changed in the conversation since the last time.
    func save() async {
        let ids = await environment.lastIDs
        let work = await background?.unreported.map { "\($0.id) \($0.tool): \($0.what.prefix(200))" } ?? []
        let state = ConversationState(
            thread: thread.header, instructions: instructions, tools: tools.map(\.name), build: build,
            absence: thread.endsWithNote ? absence : nil, ids: ids, backgroundID: await background?.lastID ?? 0, backgroundWork: work,
            request: requestUnderWay, stoppedRequest: stoppedRequest, readSkills: loadedSkillFingerprints,
            touchedApps: touchedBundleIDsInThread,
            requestsSinceJournal: requestsSinceJournal, promptTokens: lastPromptTokens, bytesPerToken: bytesPerToken
        )
        do {
            try store.saveConversation(
                state: String(decoding: JSONEncoder().encode(state), as: UTF8.self),
                from: thread.unsaved, messages: thread.unsavedMessages(), at: clock()
            )
            thread.markSaved()
        } catch {
            CtrlLogger.shared.error("thread", "Could not save the conversation: \(error)")
            saveProblem = "\(error)"
        }
    }

    /// Why the conversation could not be saved, if it could not be since the last call.
    public func takeSaveProblem() -> String? {
        defer { saveProblem = nil }
        return saveProblem
    }

    /// Stops everything, for good. A request that is cut off by this is remembered as not done.
    public func shutDown() async {
        isShuttingDown = true
        await cancelAllTurns(reason: "ctrl quit")
    }

    // MARK: - The Model

    /// Talks to this model from now on. A request that is waiting for the old one is asked again.
    public func use(_ model: InferenceBackend, config: HostSettings) {
        inference = model
        self.config = config
        modelsUsed += 1
        contextWindow = nil
        hasBeenRead = false
        modelRequest?.cancel()
    }

    /// Has the model server read the conversation, so that the next request finds it ready.
    @discardableResult
    public func warmUpThread() async throws -> ChatResponse {
        guard await acquireTurnSlot() else { throw CancellationError() }
        defer { releaseTurnSlot() }
        await wakeUp()
        return try await readConversation()
    }

    func readConversation() async throws -> ChatResponse {
        thread.prepare(for: modelIdentity)
        let thinks = config.thinkingMode == .on
        let messages = thread.endsWithNote ? thread.fullMessages.dropLast() : thread.fullMessages + [.userText(thread.silenceRequest)]
        let response = try await collectStreamOnce(messages: messages, options: ChatRequestOptions(
            model: config.modelID, enableThinking: thinks, maxTokens: thinks ? 96 : 32, silenceLimitSeconds: silenceLimit
        ))
        hasBeenRead = true
        noteSize(of: response)
        return response
    }

    var modelIdentity: String { "\(config.apiProtocol.rawValue) \(config.serverBaseURL.absoluteString) \(config.modelID)" }

    /// Keeps track of how long the conversation is, from what the server counted.
    func noteSize(of response: ChatResponse) {
        guard response.usage.promptTokens > 0 else { return }
        lastPromptTokens = response.usage.promptTokens
        if lastPromptTokens > 1_000 { bytesPerToken = Double(thread.size + toolBytes) / Double(lastPromptTokens) }
    }

    private var toolBytes: Int { tools.reduce(0) { $0 + $1.description.utf8.count } }

    /// About how long the conversation is. Zero until the model has read it.
    public var conversationTokens: Int { lastPromptTokens == 0 ? 0 : estimatedTokens }

    var estimatedTokens: Int { max(lastPromptTokens, Int(Double(thread.size + toolBytes) / bytesPerToken)) }

    /// How long the server may stay silent. It says nothing while it reads, and it may have to read everything again.
    var silenceLimit: TimeInterval { ChatRequestOptions().silenceLimitSeconds + Double(estimatedTokens) / 1_000 }

    /// Reading this much takes long enough for the user to wonder.
    var takesLongToRead: Bool { !hasBeenRead && estimatedTokens > 30_000 }

    // MARK: - Making Room

    /// How long the conversation may get. The last fifth of the limit is for what the model writes.
    /// Nil if there is no limit that ctrl knows of. Then the server says when it is too long.
    var roomForConversation: Int? { contextLimit.map { $0 / 5 * 4 } }

    /// What the settings say, but never more than the model can read.
    private var contextLimit: Int? { [config.contextLimit, contextWindow].compactMap { $0 }.min() }

    /// Cuts the conversation to about half of the limit. What the journal covers goes first; if that is not
    /// enough, old results are emptied. Returns whether anything went.
    func makeRoom() -> Bool {
        let before = estimatedTokens
        let limit = min(contextLimit ?? before, before)
        let target = limit / 2
        func bytes(_ tokens: Int) -> Int { Int(Double(tokens) * bytesPerToken) }
        var changed = false
        do {
            let standing = try currentStanding()
            let fixed = systemPrompt.utf8.count + toolBytes
            if try thread.trim(to: max(0, bytes(target) - fixed), journalRoom: bytes((contextLimit ?? before) / 10), journal: store.journal(before:)) {
                thread.rewriteFirstPart(prompt: systemPrompt, standing: standing)
                loadedSkillFingerprints = loadedSkillFingerprints.filter { thread.holds(skill: $0.key) }
                changed = true
            }
        } catch {
            CtrlLogger.shared.error("thread", "Could not trim the conversation: \(error)")
        }
        if thread.size + toolBytes > bytes(target) / 4 * 5 { changed = thread.makeRoom() || changed }
        guard changed else { return false }
        activeShotsByHash.removeAll()
        lastPromptTokens = 0
        hasBeenRead = false
        CtrlLogger.shared.info("thread", "Trimmed the conversation from about \(before) to \(estimatedTokens) tokens")
        return true
    }

    // MARK: - While the User Is Away

    public struct Tidied: Equatable, Sendable {
        public var entry: JournalEntry?
        public var hotwords = 0
        public var skills = 0
        /// How many screenshots ctrl let go of.
        public var screenshots = 0
        /// Parts of the reply that could not be used.
        public var problems: [String] = []
        /// Notes that are only in the journal, because saving them as skills failed.
        public var unsavedSkills: [String] = []
        public var trimmed = false
    }

    /// Writes the journal, in which ctrl also lets go of screenshots, and shortens the conversation if that will soon be
    /// needed, so that neither happens while the user waits. Changes nothing if it is cancelled. Nil if there was nothing to do.
    public func tidyUp() async throws -> Tidied? {
        guard await acquireTurnSlot() else { throw CancellationError() }
        defer { releaseTurnSlot() }
        await wakeUp()
        var tidied = try await writeJournal()

        if let contextLimit, lastPromptTokens >= contextLimit / 10 * 7, makeRoom() {
            tidied = tidied ?? Tidied()
            tidied?.trimmed = true
        }
        await save()
        if !hasBeenRead { _ = try await readConversation() }
        return tidied
    }

    /// Adds an entry about everything since the last one, saves the words and skill notes learned from it, and puts what ctrl
    /// wrote about screenshots in their place.
    private func writeJournal() async throws -> Tidied? {
        guard requestsSinceJournal > 0, thread.header.journaled < thread.messages.count else { return nil }
        let start = thread.times[thread.header.journaled]
        let end = thread.times[thread.messages.count - 1]

        let (skillsText, shownSkills) = skillsToConsolidate()
        let instructions = try (journalPrompt ?? PromptLoader.load("journal.md"))
            .replacingOccurrences(of: "{since}", with: ThreadSession.minute(start))
            .replacingOccurrences(of: "{screenshots}", with: thread.screenshotIDs.isEmpty ? "none" : thread.screenshotIDs.joined(separator: ", "))
        thread.prepare(for: modelIdentity)
        // Tools and thinking stay as they are in the conversation, or the server cannot reuse what it has already read.
        var messages = thread.fullMessages + [.userText([skillsText, instructions].filter { !$0.isEmpty }.joined(separator: "\n\n"))]
        let options = ChatRequestOptions(model: config.modelID, enableThinking: config.thinkingMode == .on, silenceLimitSeconds: silenceLimit)
        var response = try await collectStream(messages: messages, options: options, onEvent: nil)
        try Task.checkCancellation()
        hasBeenRead = true
        let reply: JournalReply
        do {
            reply = try JournalReply(response)
        } catch let error as JournalError {
            CtrlLogger.shared.warn("journal", "Asking for a correction. \(error)")
            messages.append(.assistant(content: response.content, toolCalls: response.toolCalls, thinkingBlocks: response.thinkingBlocks))
            messages += response.toolCalls.map { .tool(callID: $0.id, name: $0.name, content: #"{"ok":false,"error":"no_tools_now"}"#) }
            messages.append(.userText("\(error)\n\nDo not call any tools now. Return only the corrected JSON object."))
            response = try await collectStream(messages: messages, options: options, onEvent: nil)
            try Task.checkCancellation()
            reply = try JournalReply(response)
        }

        var tidied = Tidied(problems: reply.problems)
        var text = reply.journal
        if await !environment.isDryRun {
            let (saved, failed) = saveLearnedSkills(reply.skills, shown: shownSkills)
            tidied.skills = saved
            tidied.unsavedSkills = failed.map(\.problem)
            // What could not be saved as a skill is not lost with the conversation.
            if !failed.isEmpty { text += "\n\nNot saved as skills:\n" + failed.map { "- [\($0.name)] \($0.notes)" }.joined(separator: "\n") }
            for word in reply.hotwords {
                try store.upsertHotword(term: word, source: "learned_stt", pinned: false)
                tidied.hotwords += 1
            }
            text = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { tidied.entry = try store.addJournalEntry(text, from: start, to: end) }
        }
        letGo(of: reply.screenshots, in: &tidied)
        thread.header.journaled = thread.messages.count
        requestsSinceJournal = 0
        touchedBundleIDsInThread.removeAll()
        return tidied
    }

    /// A screenshot stays unless ctrl let go of it and wrote down what it showed.
    private func letGo(of screenshots: [JournalReply.Screenshot], in tidied: inout Tidied) {
        let inView = thread.screenshotIDs
        let decided = Dictionary(screenshots.map { ($0.id, $0) }, uniquingKeysWith: { $1 })
        var notes: [String: String] = [:]
        for id in inView {
            guard let screenshot = decided[id] else {
                tidied.problems.append("Screenshot \(id) stays, because the reply did not mention it.")
                continue
            }
            if screenshot.keep { continue }
            guard !screenshot.showed.isEmpty else {
                tidied.problems.append("Screenshot \(id) stays, because the reply did not say what it showed.")
                continue
            }
            notes[id] = screenshot.showed
        }
        let unknown = Set(decided.keys).subtracting(inView).sorted()
        if !unknown.isEmpty { tidied.problems.append("The reply names screenshots that are not in view: \(unknown.joined(separator: ", ")).") }
        guard !notes.isEmpty else { return }
        thread.replaceScreenshots(with: notes)
        activeShotsByHash = activeShotsByHash.filter { notes[$0.value] == nil }
        hasBeenRead = false
        tidied.screenshots = notes.count
    }

    /// Preferences and the skills this part of the conversation touched, whole, and the names of those that may be replaced.
    private func skillsToConsolidate() -> (text: String, shown: Set<String>) {
        let relevant = skillStore.listIndex().skills.filter { skill in
            skill.category == .preference || loadedSkillFingerprints[skill.name] != nil
                || skill.bundleIDs.contains { touchedBundleIDsInThread.contains($0.lowercased()) }
        }
        var blocks: [String] = []
        var shown: Set<String> = []
        for skill in relevant {
            do {
                let body = try skillStore.readSkill(name: skill.name).body
                blocks.append("### \(skill.name) (\(skill.category.rawValue), bundles: \(skill.bundleIDs.joined(separator: ", ")))\n\(body)")
                shown.insert(skill.name)
            } catch {
                CtrlLogger.shared.warn("journal", "Could not show skill '\(skill.name)': \(error)")
            }
        }
        guard !blocks.isEmpty else { return ("", []) }
        return ("<existing_skills>\n\(blocks.joined(separator: "\n\n"))\n</existing_skills>", shown)
    }

    private struct FailedSkill {
        var name: String
        var notes: String
        var problem: String
    }

    private func saveLearnedSkills(_ learned: [JournalReply.Skill], shown: Set<String>) -> (saved: Int, failed: [FailedSkill]) {
        let known = Dictionary(uniqueKeysWithValues: skillStore.listIndex().skills.map { ($0.name, $0) })
        var saved = 0
        var failed: [FailedSkill] = []
        for skill in learned {
            let existing = known[skill.name]
            let notes = skill.notes.isEmpty ? String((skill.content ?? "").prefix(160)) : skill.notes.joined(separator: "; ")
            if let app = skill.bundleIDs.first(where: { SafetyGate.isExcluded(bundleID: $0, appName: nil, excludedBundleIDs: config.excludedBundleIDs) }) {
                failed.append(FailedSkill(name: skill.name, notes: notes, problem: "Skipped skill '\(skill.name)', which is about the excluded app \(app)."))
                continue
            }
            let description = SkillStore.description(existing?.description ?? skill.description, fallback: "Learned notes for \(skill.name).")
            do {
                let mayReplace = existing == nil || shown.contains(skill.name)
                if skill.content != nil, !mayReplace, skill.notes.isEmpty { throw SkillError.replacedUnseen(skill.name) }
                if let content = skill.content, mayReplace {
                    _ = try skillStore.writeSkill(
                        name: skill.name, description: description, category: skill.category ?? existing?.category,
                        bundleIDs: skill.bundleIDs.isEmpty ? nil : Set((existing?.bundleIDs ?? []) + skill.bundleIDs).sorted(),
                        body: content, excludedBundleIDs: config.excludedBundleIDs
                    )
                    saved += 1
                } else if try skillStore.mergeNotes(
                    name: skill.name, description: description, category: skill.category, bundleIDs: skill.bundleIDs,
                    notes: skill.notes, excludedBundleIDs: config.excludedBundleIDs
                ) != nil {
                    saved += 1
                }
            } catch {
                CtrlLogger.shared.warn("journal", "Could not save skill '\(skill.name)': \(error)")
                failed.append(FailedSkill(name: skill.name, notes: notes, problem: "Could not save skill '\(skill.name)': \(error)"))
            }
        }
        return (saved, failed)
    }
}

public enum JournalError: Error, CustomStringConvertible, Sendable {
    case invalidReply(String)

    public var description: String {
        switch self {
        case .invalidReply(let detail): return "This journal reply can't be used: \(detail)"
        }
    }
}

/// What the model answers to `journal.md`. One malformed skill does not spoil the rest.
struct JournalReply {
    struct Skill {
        var name: String
        var description: String?
        var category: SkillCategory?
        var bundleIDs: [String]
        var content: String?
        var notes: [String]
    }

    struct Screenshot {
        var id: String
        var keep: Bool
        /// Takes the screenshot's place if it isn't kept.
        var showed: String
    }

    var journal: String
    var hotwords: [String]
    var skills: [Skill] = []
    var screenshots: [Screenshot] = []
    /// Parts that had to be left out.
    var problems: [String] = []

    init(_ response: ChatResponse) throws {
        guard response.toolCalls.isEmpty else { throw JournalError.invalidReply("tool calls instead of JSON") }
        guard response.finishReason != "length" else {
            throw JournalError.invalidReply("cut off by the model server after \(response.usage.completionTokens) tokens")
        }
        try self.init(response.content)
    }

    init(_ reply: String) throws {
        var text = reply.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("```") {
            var lines = text.components(separatedBy: .newlines).dropFirst()
            if lines.last?.trimmingCharacters(in: .whitespaces) == "```" { lines.removeLast() }
            text = lines.joined(separator: "\n")
        }
        let value: JSONValue
        do {
            value = try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
        } catch {
            throw JournalError.invalidReply("\(error)")
        }
        guard case .object(let root) = value, let journal = root["journal"]?.coercedString else {
            throw JournalError.invalidReply("there is no \"journal\" text in it")
        }
        self.journal = journal.trimmingCharacters(in: .whitespacesAndNewlines)
        hotwords = Self.items(root["learned_hotwords"]).compactMap { item in
            if case .object(let word) = item { word["term"]?.coercedString } else { item.coercedString }
        }.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }

        for item in Self.items(root["skill_updates"]) {
            guard case .object(let fields) = item,
                  let name = fields["name"]?.coercedString?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else {
                problems.append("Left out a skill without a name.")
                continue
            }
            let content = fields["content"]?.coercedString?.trimmingCharacters(in: .whitespacesAndNewlines)
            let notes = Self.strings(fields["notes"])
            guard content?.isEmpty == false || !notes.isEmpty else {
                problems.append("Left out skill '\(name)', which had nothing in it.")
                continue
            }
            let ids = Self.strings(fields["bundle_ids"]).flatMap { id -> [String] in
                if let valid = try? SkillStore.parseAndValidateBundleIDs([id]) { return valid }
                CtrlLogger.shared.warn("journal", "Ignoring invalid bundle ID '\(id)' of skill '\(name)'")
                return []
            }
            skills.append(Skill(
                name: SkillStore.slugify(name), description: fields["description"]?.coercedString,
                category: fields["category"]?.coercedString.flatMap {
                    SkillCategory(rawValue: $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
                },
                bundleIDs: Set(ids).sorted(), content: content?.isEmpty == false ? content : nil, notes: notes
            ))
        }

        for item in Self.items(root["screenshots"]) {
            guard case .object(let fields) = item,
                  let id = fields["id"]?.coercedString?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty else {
                problems.append("Left out a screenshot without an ID.")
                continue
            }
            screenshots.append(Screenshot(
                id: id, keep: fields["keep"]?.coercedBool ?? false,
                showed: fields["showed"]?.coercedString?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            ))
        }
    }

    private static func items(_ value: JSONValue?) -> [JSONValue] {
        switch value {
        case .array(let items): items
        case nil, .null: []
        case .some(let single): [single]
        }
    }

    private static func strings(_ value: JSONValue?) -> [String] {
        items(value).compactMap { $0.coercedString?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }
}
