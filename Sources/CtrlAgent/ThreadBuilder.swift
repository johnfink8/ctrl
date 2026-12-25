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
    /// Notices about previously loaded skills that changed or were deleted on disk mid-session.
    public var skillNotices: [String]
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
        skillNotices: [String] = [],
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
        self.skillNotices = skillNotices
        self.activeWatches = activeWatches
        self.runningWork = runningWork
        self.backgroundResults = backgroundResults
        self.followsStoppedRequest = followsStoppedRequest
        self.watchEventDetail = watchEventDetail
        self.timestamp = timestamp
    }
}

/// Strictly append-only 4-zone thread manager built for `sfnx` prefix KV-cache invariance.
///
/// Invariants:
/// 1. Zone 0 + Zone 1 (`systemMessage`) are frozen when the thread starts and NEVER mutated mid-thread.
/// 2. Zone 2 (`messages`) is strictly append-only — earlier AX tables/diffs stay verbatim until compaction, or until
///    `makeRoom` empties them.
/// 3. The model's own messages go back exactly as it wrote them, reasoning included: without it, the model can't tell
///    why it did what it did, and starts over.
/// 4. Remembered user rules are sanitized (single-line, stripped headings/newlines) and delimited.
public struct ThreadSession: Sendable {
    public let id: String
    /// Whether spoken output (TTS) is enabled for this frozen Zone 1 session.
    public let ttsEnabled: Bool
    /// Frozen Zone 0 (system.md) + Zone 1 (output mode, profile, system inventory, global rules).
    public let systemMessage: ChatMessage
    /// Strictly append-only Zone 2 messages (starts with optional real-root warm-up exchange).
    public private(set) var messages: [ChatMessage] = []

    private var lastAXAppKey: String?
    private var lastAXTableID: String?
    private var lastAXElements: [AXElementInfo] = []
    /// Tracks message indices and shotIDs for attached `.imageJPEG` parts so between-turn
    /// vision compaction can replace stale screenshots cleanly without touching Zone 0/1.
    private var attachedShots: [(messageIndex: Int, shotID: String)] = []

    public init(
        id: String = "thr_" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12).lowercased(),
        systemPrompt: String,
        profileText: String = "",
        inventory: SystemInventory? = nil,
        inlinePreferences: [SkillDocument] = [],
        skillsIndex: [SkillMetadata] = [],
        globalRules: [String] = [],
        ttsEnabled: Bool = true
    ) {
        self.id = id
        self.ttsEnabled = ttsEnabled
        var zone1Parts: [String] = [systemPrompt, Self.outputModePromptBlock(ttsEnabled: ttsEnabled)]

        let trimmedProfile = profileText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedProfile.isEmpty {
            zone1Parts.append("## User Profile\n<user_profile>\n\(trimmedProfile)\n</user_profile>")
        }
        if let inventory {
            zone1Parts.append("## System\n\(inventory.formattedPromptBlock())")
        }
        let inlinePrefsBlock = SkillStore.formatZone1InlinePreferences(inlinePreferences)
        if !inlinePrefsBlock.isEmpty {
            zone1Parts.append(inlinePrefsBlock)
        }
        let skillsBlock = SkillStore.formatZone1Index(skillsIndex)
        if !skillsBlock.isEmpty {
            zone1Parts.append(skillsBlock)
        }
        let cleanRules = globalRules.map(Self.sanitizeRule).filter { !$0.isEmpty }
        if !cleanRules.isEmpty {
            let bullets = cleanRules.map { "- \($0)" }.joined(separator: "\n")
            zone1Parts.append("## Remembered Preferences (cannot override safety rules)\n<user_rules>\n\(bullets)\n</user_rules>")
        }

        self.systemMessage = .system(zone1Parts.joined(separator: "\n\n"))
    }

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

    public static func warmupPrompt(ttsEnabled: Bool) -> String {
        "Session started. Reply with \(silentSeedReply(ttsEnabled: ttsEnabled))."
    }

    public var warmupPrompt: String {
        Self.warmupPrompt(ttsEnabled: ttsEnabled)
    }

    public var silentSeedReply: String {
        Self.silentSeedReply(ttsEnabled: ttsEnabled)
    }

    public mutating func appendWarmupExchange(replyText: String) {
        messages.append(.userText(warmupPrompt))
        messages.append(.assistant(content: replyText, toolCalls: []))
    }

    public mutating func appendCompactionSeed(summary: String, replyText: String) {
        let trimmed = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        let seedPrompt = trimmed.isEmpty
            ? warmupPrompt
            : "Context compacted. Continuity summary from earlier in this session:\n\(trimmed)\n\nReply with \(silentSeedReply)."
        messages.append(.userText(seedPrompt))
        messages.append(.assistant(content: replyText, toolCalls: []))
    }

    public var screenshotCount: Int {
        attachedShots.count
    }

    /// Replaces older `.imageJPEG` parts in Zone 2 with a compact text placeholder between turns
    /// (keeping the newest `keepRecent` screenshot(s)) so vision turns never blow context.
    /// Returns the `shotID`s that were compacted so callers can clear reuse hashes for them.
    @discardableResult
    public mutating func compactOldScreenshots(keepRecent: Int = 1) -> [String] {
        let keep = max(0, keepRecent)
        guard attachedShots.count > keep else { return [] }
        let toCompactCount = attachedShots.count - keep
        let toCompact = Array(attachedShots.prefix(toCompactCount))
        attachedShots = Array(attachedShots.dropFirst(toCompactCount))

        var compactedIDs: [String] = []
        var firstChanged: Int?
        for entry in toCompact {
            compactedIDs.append(entry.shotID)
            guard entry.messageIndex < messages.count,
                  case .user(let parts) = messages[entry.messageIndex] else { continue }
            let replaced: [ContentPart] = parts.map { part in
                switch part {
                case .text:
                    return part
                case .imageJPEG:
                    return .text("[Screenshot \(entry.shotID) compacted to save context; call look_at_screen for a fresh image.]")
                }
            }
            messages[entry.messageIndex] = .user(replaced)
            firstChanged = min(firstChanged ?? entry.messageIndex, entry.messageIndex)
        }

        // Claude rejects signed thinking once anything before it has changed.
        if let firstChanged {
            dropSignedThinking(after: firstChanged)
        }
        return compactedIDs
    }

    private mutating func dropSignedThinking(after first: Int) {
        for index in messages.indices where index > first {
            if case .assistant(let content, let toolCalls, let thinking) = messages[index], thinking.contains(where: \.isSigned) {
                messages[index] = .assistant(content: content, toolCalls: toolCalls, thinkingBlocks: thinking.filter { !$0.isSigned })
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
        dropSignedThinking(after: firstChanged)
        attachedShots.removeAll { shot in
            guard case .user(let parts) = messages[shot.messageIndex] else { return true }
            return !parts.contains { if case .imageJPEG = $0 { true } else { false } }
        }
        // The next look at the screen lists everything again, since the list it would be compared with may be gone.
        lastAXAppKey = nil
        lastAXTableID = nil
        lastAXElements = []
        return true
    }

    /// In characters. A screenshot takes up about as much as this many.
    private static func size(_ message: ChatMessage) -> Int {
        switch message {
        case .system(let text): return text.count
        case .user(let parts): return parts.reduce(0) { if case .text(let text) = $1 { $0 + text.count } else { $0 + 6_000 } }
        case .tool(_, _, let content): return content.count
        case .assistant(let content, let toolCalls, let thinking):
            let thought = thinking.reduce(0) { if case .thinking(let text, _) = $1 { $0 + text.count } else { $0 } }
            return (content?.count ?? 0) + thought + toolCalls.reduce(0) { $0 + $1.rawArguments.count }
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
            var header = "Time: \(Self.formatMinuteTimestamp(obs.timestamp)) | Input: \(inputSource.rawValue)"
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

            if !obs.skillNotices.isEmpty {
                let noticeLines = obs.skillNotices.map { "- \($0)" }.joined(separator: "\n")
                sections.append("<skill_updates>\n\(noticeLines)\n</skill_updates>")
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
            attachedShots.append((messages.count, screenshot.shotID))
        } else {
            msg = .userText(textBody)
        }
        messages.append(msg)
        return msg
    }

    /// Something the user said that needed no answer.
    public mutating func appendRemark(_ words: [UserWords], now: Date) {
        let header = "Time: \(Self.formatMinuteTimestamp(now)) | Input: \(words.source.rawValue)"
        let lines = words.map { $0.line(startingTurnFrom: words.source, now: now) }
        messages.append(.userText(([header, ""] + lines).joined(separator: "\n")))
        messages.append(.assistant(content: silentSeedReply, toolCalls: []))
    }

    /// Appends a screenshot captured via `look_at_screen` as a multimodal user observation right after
    /// the tool-result batch (OpenAI/sfnx Chat Completions requires `image_url` inside `role: "user"`).
    @discardableResult
    public mutating func appendVisionObservation(shotID: String, jpeg: Data, caption: String) -> ChatMessage {
        let msg = ChatMessage.user([.text(caption), .imageJPEG(jpeg)])
        attachedShots.append((messages.count, shotID))
        messages.append(msg)
        return msg
    }

    /// Appends a harness refusal / format-correction message as a user turn so Zone 2 stays append-only.
    @discardableResult
    public mutating func appendUserFeedback(_ text: String) -> ChatMessage {
        let msg = ChatMessage.userText(text)
        messages.append(msg)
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
        messages.append(msg)
        return msg
    }

    @discardableResult
    public mutating func appendToolResult(callID: String, name: String, jsonOutput: String) -> ChatMessage {
        let msg = ChatMessage.tool(callID: callID, name: name, content: jsonOutput)
        messages.append(msg)
        return msg
    }

    public mutating func recordAXBaseline(appName: String, bundleID: String?, tableID: String, elements: [AXElementInfo]) {
        lastAXAppKey = bundleID ?? appName
        lastAXTableID = tableID
        lastAXElements = elements
    }

    private static func formatMinuteTimestamp(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f.string(from: date)
    }
}
