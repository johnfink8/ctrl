import CtrlCore
import CtrlInference
import CtrlSystem
import Foundation

/// Observation of the frontmost macOS desktop state captured at turn start.
public struct DesktopObservation: Sendable {
    public var appName: String?
    public var bundleID: String?
    public var pid: pid_t?
    public var runningApps: [String]
    public var tableID: String?
    public var elements: [AXElementInfo]
    public var truncated: Bool
    /// The app was too slow to list everything in the time allowed.
    public var outOfTime: Bool
    public var appRules: [String]
    /// Slugs of indexed skills matching the frontmost app's bundle ID that have not yet been read (or changed on disk).
    public var matchingSkills: [String]
    /// Slugs of pending skill drafts awaiting user approval (`~/.ctrl/skills/.pending/`).
    public var pendingSkills: [String]
    /// What the model was told earlier and no longer holds.
    public var changes: [String]
    /// Compact summaries of currently active background watches (empty when none).
    public var activeWatches: [String]
    /// Tool calls still running in the background.
    public var runningWork: [String]
    /// `<background_result>` blocks of tool calls that finished since the last turn.
    public var backgroundResults: [String]
    /// The turn before this one was cut short, and its request is still in the thread, unanswered.
    public var followsStoppedRequest: Bool
    /// Finding #1: Structured event detail for `inputSource == .watch` turns, placed in observation
    /// metadata instead of user consent text.
    public var watchEventDetail: String?
    public var timestamp: Date

    public init(
        appName: String? = nil,
        bundleID: String? = nil,
        pid: pid_t? = nil,
        runningApps: [String] = [],
        tableID: String? = nil,
        elements: [AXElementInfo] = [],
        truncated: Bool = false,
        outOfTime: Bool = false,
        appRules: [String] = [],
        matchingSkills: [String] = [],
        pendingSkills: [String] = [],
        changes: [String] = [],
        activeWatches: [String] = [],
        runningWork: [String] = [],
        backgroundResults: [String] = [],
        followsStoppedRequest: Bool = false,
        watchEventDetail: String? = nil,
        timestamp: Date = Date()
    ) {
        self.appName = appName
        self.bundleID = bundleID
        self.pid = pid
        self.runningApps = runningApps
        self.tableID = tableID
        self.elements = elements
        self.truncated = truncated
        self.outOfTime = outOfTime
        self.appRules = appRules
        self.matchingSkills = matchingSkills
        self.pendingSkills = pendingSkills
        self.changes = changes
        self.activeWatches = activeWatches
        self.runningWork = runningWork
        self.backgroundResults = backgroundResults
        self.followsStoppedRequest = followsStoppedRequest
        self.watchEventDetail = watchEventDetail
        self.timestamp = timestamp
    }
}

/// The conversation. There is one, and it goes on for as long as ctrl exists.
///
/// 1. The first part (`systemMessage`) stays as it is, and messages are only ever added. The model server then has to
///    read only what is new. What changes in between reaches the model with the next request.
/// 2. When the conversation gets too long, `trim` replaces its oldest part with the journal. Only then is the first part
///    written anew.
/// 3. The model's own messages go back exactly as it wrote them, reasoning included: without it, the model can't tell
///    why it did what it did, and starts over.
/// 4. Remembered user rules are sanitized (single-line, stripped headings/newlines) and delimited.
///
/// Comments elsewhere call the tools zone 0, the first part zone 1, the messages zone 2, and the newest request zone 3.
public struct ThreadSession: Sendable {
    /// What is saved besides the messages.
    struct Header: Codable, Equatable, Sendable {
        var id: String
        var system: String
        var told: Standing.Told
        /// How many messages at the start hold the journal, in place of what was dropped.
        var front = 0
        /// The journal covers everything before this message.
        var journaled = 0
        /// Where the last note from ctrl itself is.
        var note: Int?
        /// The model that wrote the replies so far. Another one can't use what only this one can read.
        var writer: String?
        /// Which messages hold which screenshots.
        var shots: [Shot] = []
    }

    struct Shot: Codable, Equatable, Sendable {
        var message: Int
        var id: String
    }

    var header: Header
    public private(set) var messages: [ChatMessage] = []
    /// When each message was added.
    private(set) var times: [Double] = []
    /// The first message that is not saved as it is now.
    private(set) var unsaved = 0

    private var lastAXAppKey: String?
    private var lastAXTableID: String?
    private var lastAXElements: [AXElementInfo] = []

    public var id: String { header.id }
    /// Whether the model was last told that it can speak.
    public var ttsEnabled: Bool { header.told.speaks }
    public var systemMessage: ChatMessage { .system(header.system) }

    init(prompt: String, standing: Standing) {
        header = Header(
            id: "thr_" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12).lowercased(),
            system: standing.systemText(prompt: prompt), told: standing.told
        )
    }

    public init(
        systemPrompt: String,
        profileText: String = "",
        inventory: SystemInventory? = nil,
        inlinePreferences: [SkillDocument] = [],
        skillsIndex: [SkillMetadata] = [],
        globalRules: [String] = [],
        ttsEnabled: Bool = true
    ) {
        self.init(prompt: systemPrompt, standing: Standing(
            profile: profileText, machine: inventory?.formattedPromptBlock() ?? "", rules: globalRules,
            preferences: inlinePreferences, skills: skillsIndex, speaks: ttsEnabled
        ))
    }

    // MARK: - Saving

    /// A conversation as it was saved.
    init(header: Header, saved: [SavedMessage]) throws {
        self.header = header
        messages = try saved.map { try JSONDecoder().decode(ChatMessage.self, from: Data($0.json.utf8)) }
        times = saved.map(\.at)
        unsaved = messages.count
    }

    func unsavedMessages() throws -> [SavedMessage] {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try zip(times, messages).dropFirst(unsaved).map {
            SavedMessage(at: $0, json: String(decoding: try encoder.encode($1), as: UTF8.self))
        }
    }

    mutating func markSaved() { unsaved = messages.count }

    /// Goes back to how the conversation was, which may have been saved differently since.
    mutating func rollBack(to earlier: ThreadSession) {
        let same = zip(messages, earlier.messages).prefix { $0 == $1 }.count
        let unsaved = min(unsaved, earlier.unsaved, same)
        self = earlier
        self.unsaved = unsaved
    }

    /// Gives every call that never got a result this one, since a conversation can't go on without them.
    mutating func answerOpenCalls(_ json: String) {
        guard let last = messages.lastIndex(where: { if case .assistant = $0 { true } else { false } }),
              case .assistant(_, let calls, _) = messages[last] else { return }
        let answered = messages[last...].compactMap { if case .tool(let id, _, _) = $0 { id } else { nil } }
        for call in calls where !answered.contains(call.id) {
            appendToolResult(callID: call.id, name: call.name, jsonOutput: json)
        }
    }

    private mutating func append(_ message: ChatMessage, at now: Date = Date()) {
        messages.append(message)
        times.append(now.timeIntervalSince1970)
    }

    private mutating func changed(from index: Int) { unsaved = min(unsaved, index) }

    /// Writes the first part anew. The server then has to read everything again.
    mutating func rewriteFirstPart(prompt: String, standing: Standing) {
        header.system = standing.systemText(prompt: prompt)
        header.told = standing.told
        dropSignedThinking(after: -1)
    }

    /// Leaves out what only the model that wrote it can read.
    mutating func prepare(for writer: String) {
        guard header.writer != writer else { return }
        if header.writer != nil {
            dropSignedThinking(after: -1)
            for index in messages.indices {
                guard case .assistant(let content, var calls, let thinking) = messages[index],
                      calls.contains(where: { $0.extraContent != nil }) else { continue }
                for call in calls.indices { calls[call].extraContent = nil }
                messages[index] = .assistant(content: content, toolCalls: calls, thinkingBlocks: thinking)
                changed(from: index)
            }
        }
        header.writer = writer
    }

    // MARK: - Notes from ctrl

    /// Whether nothing has happened since ctrl's last note.
    var endsWithNote: Bool { header.note.map { $0 == messages.count - 2 } ?? false }

    /// Tells the model something about ctrl itself, with the silent answer already given. It takes the place of the last
    /// note if nothing has happened since.
    mutating func appendNote(_ text: String, at now: Date) {
        if endsWithNote {
            messages.removeLast(2)
            times.removeLast(2)
            changed(from: messages.count)
            header.journaled = min(header.journaled, messages.count)
        }
        header.note = messages.count
        append(.userText("\(text)\n\n\(silenceRequest)"), at: now)
        append(.assistant(content: silentSeedReply, toolCalls: []), at: now)
    }

    public var silenceRequest: String { "Reply with \(silentSeedReply)." }

    // MARK: - Trimming

    /// Drops the oldest requests that the journal covers, until about `target` bytes are left, and puts the journal in
    /// their place. Returns whether anything went.
    mutating func trim(to target: Int, journalRoom: Int, journal: (_ before: Double) throws -> [JournalEntry]) rethrows -> Bool {
        let sizes = messages.map(Self.size)
        let last = min(header.journaled, messages.count - 1)
        var left = sizes.dropFirst(header.front).reduce(0, +)
        // The journal in front may be longer than there is room for now, if the limit was lowered.
        var cut = header.front < messages.count && sizes.prefix(header.front).reduce(0, +) > journalRoom ? header.front : nil
        for index in sizes.indices where index > header.front && index <= last {
            left -= sizes[index - 1]
            guard startsRequest(index) else { continue }
            cut = index
            if left <= target { break }
        }
        guard let cut else { return false }
        let before = self

        let entries = try journal(times[cut])
        let at = times[cut]
        messages.removeFirst(cut)
        times.removeFirst(cut)
        header.shots = header.shots.filter { $0.message >= cut }.map { Shot(message: $0.message - cut, id: $0.id) }
        header.note = header.note.flatMap { $0 >= cut ? $0 - cut : nil }
        header.journaled = max(0, header.journaled - cut)
        header.front = 0
        putInFront(entries, room: journalRoom, at: at)
        guard size < before.size else {
            self = before
            return false
        }
        dropSignedThinking(after: -1)
        forgetScreen()
        unsaved = 0
        return true
    }

    private func startsRequest(_ index: Int) -> Bool {
        guard case .user = messages[index], case .assistant(_, let calls, _) = messages[index - 1] else { return false }
        return calls.isEmpty
    }

    /// Starts the conversation with the newest of these journal entries, as many as fit in `room` bytes.
    mutating func putInFront(_ entries: [JournalEntry], room: Int, at time: Double) {
        guard !entries.isEmpty else { return }
        var left = room
        let shown = entries.reversed().prefix { entry in
            defer { left -= entry.text.utf8.count }
            return left == room || left >= entry.text.utf8.count
        }.reversed()
        var text = "Your journal of what came before the rest of this conversation."
        if let first = shown.first, shown.count < entries.count {
            text += " What is from before \(Self.minute(first.startedAt)) is not shown here. `search_history` finds it."
        }
        for entry in shown {
            text += "\n\n\(Self.span(entry))\n\(entry.text.replacingOccurrences(of: "</", with: "<\\/"))"
        }
        messages.insert(contentsOf: [
            .userText("<journal>\n\(text)\n</journal>\n\n\(silenceRequest)"),
            .assistant(content: silentSeedReply, toolCalls: []),
        ], at: 0)
        times.insert(contentsOf: [time, time], at: 0)
        header.shots = header.shots.map { Shot(message: $0.message + 2, id: $0.id) }
        header.note = header.note.map { $0 + 2 }
        header.front = 2
        header.journaled += 2
        unsaved = 0
    }

    static func span(_ entry: JournalEntry) -> String {
        let from = minute(entry.startedAt)
        let to = minute(entry.endedAt)
        if from == to { return from }
        return from.prefix(10) == to.prefix(10) ? "\(from) to \(to.suffix(5))" : "\(from) to \(to)"
    }

    /// In bytes, screenshots by what they cost to read.
    var size: Int { messages.reduce(header.system.utf8.count) { $0 + Self.size($1) } }

    // MARK: - Rules

    public static let maxRuleLength = 320

    /// Strips newlines, control characters, and leading markdown heading/XML markers so a stored rule
    /// can never inject fake prompt sections or override system instructions.
    public static func sanitizeRule(_ raw: String) -> String {
        sanitizeRuleCheckingLength(raw).text
    }

    /// Sanitizes a rule and reports whether the cleaned text exceeded `maxRuleLength` so callers like
    /// `remember` can reject overly long rules loudly instead of silently cutting them off mid-word.
    public static func sanitizeRuleCheckingLength(_ raw: String) -> (text: String, exceededLimit: Bool, originalLength: Int) {
        let strippedScalars = raw.unicodeScalars.map { s -> UnicodeScalar in
            if s == "\u{000A}" || s == "\u{000D}" || s == "\u{0085}" || s == "\u{2028}" || s == "\u{2029}" {
                return " "
            }
            if s == "<" { return "(" }
            if s == ">" { return ")" }
            return s
        }
        let collapsed = String(String.UnicodeScalarView(strippedScalars))
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
            .drop(while: { $0 == "#" || $0 == "-" || $0 == "*" || $0 == " " })
        let full = String(collapsed).trimmingCharacters(in: .whitespacesAndNewlines)
        let exceeded = full.count > maxRuleLength
        let text = exceeded ? String(full.prefix(maxRuleLength)).trimmingCharacters(in: .whitespacesAndNewlines) : full
        return (text, exceeded, full.count)
    }

    public var fullMessages: [ChatMessage] {
        [systemMessage] + messages
    }

    public static func outputModePromptBlock(ttsEnabled: Bool) -> String {
        if ttsEnabled {
            return """
            ## Output Mode
            - Speech output is **ON**.
            - Every final non-tool reply MUST be a single raw JSON object with **both** string keys: `{"speak": "...", "print": "..."}`.
            - No outer markdown code fences, no prose before or after the JSON object, and no extra keys.
            - Follow the **Output Channel Rubric**: `{"speak": "", "print": ""}` for visually obvious UI actions or ignored `live-mic` room audio; `speak` only for brief answers/confirmations/errors; `print` only for purely visual payloads; both only when a 1-sentence spoken headline pairs with scannable visual details (never duplicate prose).
            """
        } else {
            return """
            ## Output Mode
            - Speech output is **OFF** (text-only floating panel).
            - Every final non-tool reply MUST be a single raw JSON object with ONLY the `"print"` string key: `{"print": "..."}`.
            - **Do NOT include a `"speak"` key** (not even `""`) — any `"speak"` key will be refused.
            - No outer markdown code fences, no prose before or after the JSON object, and no extra keys.
            - Follow the **Output Channel Rubric**: `{"print": ""}` for visually obvious UI actions or ignored `live-mic` room audio; concise visual `print` for answers, summaries, or blockers.
            """
        }
    }

    public static func silentSeedReply(ttsEnabled: Bool) -> String {
        ttsEnabled ? "{\"speak\":\"\",\"print\":\"\"}" : "{\"print\":\"\"}"
    }

    public var silentSeedReply: String {
        Self.silentSeedReply(ttsEnabled: ttsEnabled)
    }

    public var screenshotCount: Int { header.shots.count }

    /// Whether the model read or wrote this skill in the conversation as it is now.
    func holds(skill name: String) -> Bool {
        messages.contains { message in
            guard case .assistant(_, let calls, _) = message else { return false }
            return calls.contains { call in
                guard call.name == "skill", case .string(let skill) = call.arguments.raw["name"] else { return false }
                return SkillStore.slugify(skill) == name
            }
        }
    }

    /// Replaces older `.imageJPEG` parts in Zone 2 with a compact text placeholder between turns
    /// (keeping the newest `keepRecent` screenshot(s)) so vision turns never blow context.
    /// Returns the `shotID`s that were compacted so callers can clear reuse hashes for them.
    @discardableResult
    public mutating func compactOldScreenshots(keepRecent: Int = 1) -> [String] {
        let keep = max(0, keepRecent)
        guard header.shots.count > keep else { return [] }
        let toCompact = header.shots.dropLast(keep)
        header.shots.removeFirst(toCompact.count)

        var compactedIDs: [String] = []
        var firstChanged: Int?
        for entry in toCompact {
            compactedIDs.append(entry.id)
            guard entry.message < messages.count,
                  case .user(let parts) = messages[entry.message] else { continue }
            let replaced: [ContentPart] = parts.map { part in
                switch part {
                case .text:
                    return part
                case .imageJPEG:
                    return .text("[Screenshot \(entry.id) compacted to save context; call look_at_screen for a fresh image.]")
                }
            }
            messages[entry.message] = .user(replaced)
            firstChanged = min(firstChanged ?? entry.message, entry.message)
        }

        // Claude rejects signed thinking once anything before it has changed.
        if let firstChanged {
            changed(from: firstChanged)
            dropSignedThinking(after: firstChanged)
        }
        return compactedIDs
    }

    private mutating func dropSignedThinking(after first: Int) {
        for index in messages.indices where index > first {
            if case .assistant(let content, let toolCalls, let thinking) = messages[index], thinking.contains(where: \.isSigned) {
                messages[index] = .assistant(content: content, toolCalls: toolCalls, thinkingBlocks: thinking.filter { !$0.isSigned })
                changed(from: index)
            }
        }
    }

    /// Cuts the conversation to about half its size, oldest messages first: tool results, screenshots, screen contents,
    /// reasoning and long arguments go, while what was said and done stays. The last few messages stay whole.
    /// Returns whether anything went.
    public mutating func makeRoom() -> Bool {
        let sizes = messages.map(Self.size)
        var total = sizes.reduce(0, +)
        let target = total / 2
        var firstChanged: Int?
        for index in messages.indices.dropLast(6) where total > target {
            let emptied = Self.emptied(messages[index])
            let size = Self.size(emptied)
            guard size < sizes[index] else { continue }
            messages[index] = emptied
            total -= sizes[index] - size
            firstChanged = firstChanged ?? index
        }
        guard let firstChanged else { return false }
        changed(from: firstChanged)
        dropSignedThinking(after: firstChanged)
        header.shots.removeAll { shot in
            guard case .user(let parts) = messages[shot.message] else { return true }
            return !parts.contains { if case .imageJPEG = $0 { true } else { false } }
        }
        forgetScreen()
        return true
    }

    /// The next look at the screen lists everything again, since the list it would be compared with may be gone.
    private mutating func forgetScreen() {
        lastAXAppKey = nil
        lastAXTableID = nil
        lastAXElements = []
    }

    private static func size(_ message: ChatMessage) -> Int {
        switch message {
        case .system(let text): return text.utf8.count
        case .user(let parts): return parts.reduce(0) { if case .text(let text) = $1 { $0 + text.utf8.count } else { $0 + 6_000 } }
        case .tool(_, _, let content): return content.utf8.count
        case .assistant(let content, let toolCalls, let thinking):
            let thought = thinking.reduce(0) { if case .thinking(let text, _) = $1 { $0 + text.utf8.count } else { $0 } }
            return (content?.utf8.count ?? 0) + thought + toolCalls.reduce(0) { $0 + $1.rawArguments.utf8.count }
        }
    }

    private static func emptied(_ message: ChatMessage) -> ChatMessage {
        let gone = "removed to make room"
        switch message {
        case .system:
            return message
        case .user(let parts):
            return .user(parts.map { part in
                guard case .text(let text) = part else { return .text("[Screenshot \(gone); call look_at_screen for a fresh one.]") }
                let sections = text.components(separatedBy: "\n\n").map { $0.hasPrefix("AX ") ? "[Screen contents \(gone).]" : $0 }
                return .text(sections.joined(separator: "\n\n"))
            })
        case .tool(let callID, let name, let content):
            // A skill is still being followed, long after it was read.
            guard name != "skill", content.count > 400 else { return message }
            return .tool(callID: callID, name: name, content: "\(content.prefix(200))… [the rest was \(gone); call the tool again if you need it]")
        case .assistant(let content, let toolCalls, _):
            return .assistant(content: content, toolCalls: toolCalls.map { call in
                let long = call.arguments.raw.filter { if case .string(let text) = $0.value { text.count > 400 } else { false } }
                guard !long.isEmpty else { return call }
                var raw = call.arguments.raw
                for case (let key, .string(let text)) in long {
                    raw[key] = .string("\(text.prefix(200))… [the rest was \(gone)]")
                }
                guard let data = try? JSONEncoder().encode(JSONValue.object(raw)) else { return call }
                var short = ToolCall(id: call.id, name: call.name, rawArguments: String(decoding: data, as: UTF8.self), arguments: ToolArguments(raw))
                short.extraContent = call.extraContent
                return short
            })
        }
    }

    /// - Parameter now: The time by the clock that `words` were timed with.
    @discardableResult
    public mutating func appendUserTurn(
        _ words: [UserWords],
        now: Date = Date(),
        observation: DesktopObservation?,
        screenshot: (shotID: String, jpeg: Data, caption: String)? = nil
    ) -> ChatMessage {
        let inputSource = words.source
        var sections: [String] = []

        if let obs = observation {
            var header = "Time: \(Self.minute(obs.timestamp)) | Input: \(inputSource.rawValue)"
            if let app = obs.appName {
                let b = obs.bundleID.map { " (\($0))" } ?? ""
                header += " | Frontmost: \(app)\(b)"
            }
            if !obs.runningApps.isEmpty {
                header += " | Running: \(obs.runningApps.joined(separator: ", "))"
            }
            if !obs.matchingSkills.isEmpty {
                header += " | Matching skill: \(obs.matchingSkills.joined(separator: ", "))"
            }
            if !obs.pendingSkills.isEmpty {
                header += " | Pending skill approval: \(obs.pendingSkills.joined(separator: ", "))"
            }
            if !obs.activeWatches.isEmpty {
                header += " | Active watches: \(obs.activeWatches.joined(separator: "; "))"
            }
            if !obs.runningWork.isEmpty {
                header += " | Background: \(obs.runningWork.joined(separator: "; "))"
            }
            sections.append(header)

            if !obs.changes.isEmpty {
                sections.append("<changes>\n\(obs.changes.joined(separator: "\n"))\n</changes>")
            }

            if let watchDetail = obs.watchEventDetail?.trimmingCharacters(in: .whitespacesAndNewlines), !watchDetail.isEmpty {
                sections.append("<watch_event>\n\(watchDetail)\n</watch_event>")
            }

            let cleanAppRules = obs.appRules.map(Self.sanitizeRule).filter { !$0.isEmpty }
            if !cleanAppRules.isEmpty {
                let bullets = cleanAppRules.map { "- \($0)" }.joined(separator: "\n")
                sections.append("<app_rules>\n\(bullets)\n</app_rules>")
            }

            if let tableID = obs.tableID, let app = obs.appName {
                let appKey = obs.bundleID ?? app
                if appKey == lastAXAppKey, let prevID = lastAXTableID, !lastAXElements.isEmpty {
                    let delta = ElementOrdering.formatPromptDelta(
                        previousTableID: prevID,
                        previousElements: lastAXElements,
                        newTableID: tableID,
                        appName: app,
                        bundleID: obs.bundleID,
                        newElements: obs.elements,
                        truncated: obs.truncated,
                        outOfTime: obs.outOfTime
                    )
                    sections.append(delta)
                } else {
                    let full = ElementOrdering.formatPromptTable(
                        tableID: tableID,
                        appName: app,
                        bundleID: obs.bundleID,
                        elements: obs.elements,
                        truncated: obs.truncated,
                        outOfTime: obs.outOfTime
                    )
                    sections.append(full)
                }
                lastAXAppKey = appKey
                lastAXTableID = tableID
                lastAXElements = obs.elements
            }
        }

        if let screenshot {
            sections.append(screenshot.caption)
        }
        if observation?.followsStoppedRequest == true {
            sections.append("System note: The user stopped the request before this one. It is over: do not continue, answer or mention it unless they bring it up again.")
        }
        sections += observation?.backgroundResults ?? []
        if inputSource != .background {
            sections.append(words.map { $0.line(startingTurnFrom: inputSource, now: now) }.joined(separator: "\n"))
        }
        let textBody = sections.joined(separator: "\n\n")
        let msg: ChatMessage
        if let screenshot {
            msg = .user([.text(textBody), .imageJPEG(screenshot.jpeg)])
            header.shots.append(Shot(message: messages.count, id: screenshot.shotID))
        } else {
            msg = .userText(textBody)
        }
        append(msg, at: now)
        return msg
    }

    /// Something the user said that needed no answer.
    public mutating func appendRemark(_ words: [UserWords], now: Date) {
        let header = "Time: \(Self.minute(now)) | Input: \(words.source.rawValue)"
        let lines = words.map { $0.line(startingTurnFrom: words.source, now: now) }
        append(.userText(([header, ""] + lines).joined(separator: "\n")), at: now)
        append(.assistant(content: silentSeedReply, toolCalls: []), at: now)
    }

    /// Appends a screenshot captured via `look_at_screen` as a multimodal user observation right after
    /// the tool-result batch (OpenAI/sfnx Chat Completions requires `image_url` inside `role: "user"`).
    @discardableResult
    public mutating func appendVisionObservation(shotID: String, jpeg: Data, caption: String) -> ChatMessage {
        let msg = ChatMessage.user([.text(caption), .imageJPEG(jpeg)])
        header.shots.append(Shot(message: messages.count, id: shotID))
        append(msg)
        return msg
    }

    /// Appends a harness refusal / format-correction message as a user turn so Zone 2 stays append-only.
    @discardableResult
    public mutating func appendUserFeedback(_ text: String) -> ChatMessage {
        let msg = ChatMessage.userText(text)
        append(msg)
        return msg
    }

    @discardableResult
    public mutating func appendAssistant(
        content: String?,
        toolCalls: [ToolCall],
        thinkingBlocks: [ThinkingBlock] = []
    ) -> ChatMessage {
        let said = !toolCalls.isEmpty && content?.isEmpty == true ? nil : content
        let msg = ChatMessage.assistant(content: said, toolCalls: toolCalls, thinkingBlocks: thinkingBlocks)
        append(msg)
        return msg
    }

    @discardableResult
    public mutating func appendToolResult(callID: String, name: String, jsonOutput: String) -> ChatMessage {
        let msg = ChatMessage.tool(callID: callID, name: name, content: jsonOutput)
        append(msg)
        return msg
    }

    public mutating func recordAXBaseline(appName: String, bundleID: String?, tableID: String, elements: [AXElementInfo]) {
        lastAXAppKey = bundleID ?? appName
        lastAXTableID = tableID
        lastAXElements = elements
    }

    static func minute(_ time: Double) -> String { minute(Date(timeIntervalSince1970: time)) }

    static func minute(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f.string(from: date)
    }
}
