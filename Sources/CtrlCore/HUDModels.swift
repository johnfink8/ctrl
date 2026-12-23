import Foundation

// MARK: - Follow-Up Utterance Coalescer

/// Coalesces rapid follow-up voice utterances that arrive while a turn is already running
/// (or while the user pauses mid-thought and keeps speaking) into one merged follow-up turn.
/// Single utterances when idle bypass this queue completely (zero added latency).
public struct UtteranceQueue: Equatable, Sendable {
    public struct Entry: Equatable, Sendable {
        public var text: String
        public var timestamp: Date

        public init(text: String, timestamp: Date = Date()) {
            self.text = text
            self.timestamp = timestamp
        }
    }

    public private(set) var entries: [Entry] = []

    public init() {}

    public var fragments: [String] { entries.map(\.text) }
    public var isEmpty: Bool { entries.isEmpty }
    public var count: Int { entries.count }

    /// Concise single-line preview of queued follow-up speech for the status strip.
    public var previewText: String {
        fragments.joined(separator: " ")
    }

    public mutating func enqueue(_ rawText: String, at timestamp: Date = Date()) {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        entries.append(Entry(text: trimmed, timestamp: timestamp))
    }

    public mutating func drainMerged() -> String? {
        guard !entries.isEmpty else { return nil }
        let merged = fragments.joined(separator: " ")
        entries.removeAll()
        return merged
    }

    /// Drains entries with freshness handling: drops items older than `dropAfterSeconds` and reports
    /// surviving text (annotated if oldest surviving item exceeds `staleWarningSeconds`), dropped count,
    /// and human-readable summaries of any dropped items (Finding #10).
    public mutating func drainFresh(
        now: Date = Date(),
        staleWarningSeconds: TimeInterval = 20,
        dropAfterSeconds: TimeInterval = 90
    ) -> (text: String?, droppedCount: Int, droppedTexts: [String], oldestAgeSeconds: TimeInterval) {
        guard !entries.isEmpty else { return (nil, 0, [], 0) }
        var kept: [Entry] = []
        var droppedTexts: [String] = []
        for e in entries {
            let age = max(0, now.timeIntervalSince(e.timestamp))
            if age > dropAfterSeconds {
                droppedTexts.append("\(e.text) (\(Int(age.rounded()))s old)")
            } else {
                kept.append(e)
            }
        }
        entries.removeAll()
        guard !kept.isEmpty else { return (nil, droppedTexts.count, droppedTexts, 0) }
        let oldestAge = kept.map { max(0, now.timeIntervalSince($0.timestamp)) }.max() ?? 0
        let joined = kept.map(\.text).joined(separator: " ")
        if oldestAge >= staleWarningSeconds {
            let ageSec = Int(oldestAge.rounded())
            return ("[Queued \(ageSec)s ago — verify if still relevant] \(joined)", droppedTexts.count, droppedTexts, oldestAge)
        }
        return (joined, droppedTexts.count, droppedTexts, oldestAge)
    }

    public mutating func clear() {
        entries.removeAll()
    }
}

// MARK: - Per-Turn Isolated Answer Deck

public struct AnswerEntry: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public var turnID: UUID
    public var prompt: String
    public var text: String
    public var isStreaming: Bool
    public var createdAt: Date
    /// Scheduled expiration time once this block finishes streaming (`nil` while streaming).
    public var expiresAt: Date?

    public init(
        id: UUID = UUID(),
        turnID: UUID? = nil,
        prompt: String,
        text: String,
        isStreaming: Bool,
        createdAt: Date = Date(),
        expiresAt: Date? = nil
    ) {
        self.id = id
        self.turnID = turnID ?? id
        self.prompt = prompt
        self.text = text
        self.isStreaming = isStreaming
        self.createdAt = createdAt
        self.expiresAt = expiresAt
    }
}

/// Manages the hands-free auto-scrolling Answer Feed with reading-paced, top-to-bottom block expiry.
///
/// Guarantees:
/// 1. Every turn streams into its own `turnID`-keyed entry, so overlapping/queued turns can
///    never wipe or partially truncate another turn's text.
/// 2. On completion, multi-paragraph replies split into readable blocks whose `expiresAt` clocks
///    stagger sequentially at comfortable reading speed (~240 WPM), so older blocks glide up and
///    shrink the panel smoothly as you finish reading them until it disappears.
/// 3. Transient listening/acting states and silent UI actions never clear the open feed.
public struct AnswerDeck: Equatable, Sendable {
    public let capacity: Int
    /// Chronological blocks currently displayed in the open auto-scrolling feed.
    public private(set) var visibleEntries: [AnswerEntry] = []
    /// Snapshot retained across dismiss/expiry so "Reopen Last Answer" in the menu bar still works.
    private var lastDismissedEntries: [AnswerEntry] = []

    public init(capacity: Int = 16) {
        self.capacity = max(1, capacity)
    }

    public var isVisible: Bool { !visibleEntries.isEmpty }
    public var hasHistory: Bool { !visibleEntries.isEmpty || !lastDismissedEntries.isEmpty }
    public var latest: AnswerEntry? { visibleEntries.last }
    public var hasExpiringEntries: Bool { visibleEntries.contains(where: { !$0.isStreaming && $0.expiresAt != nil }) }

    /// Monotonic scroll key that changes whenever any block is appended or receives streamed text.
    public var scrollToken: String {
        guard let last = visibleEntries.last else { return "" }
        return "\(visibleEntries.count):\(last.id.uuidString):\(last.text.count):\(last.isStreaming)"
    }

    /// Appends a streamed text delta strictly to `turnID`'s own streaming entry.
    /// Splits paragraphs live on blank lines (`\n\n`) so block IDs stay 100% stable through
    /// completion (zero end-of-stream re-layout or transition flash).
    public mutating func appendStreamDelta(turnID: UUID, prompt: String, delta: String, now: Date = Date()) {
        guard !delta.isEmpty else { return }
        if let idx = visibleEntries.lastIndex(where: { $0.turnID == turnID && $0.isStreaming }) {
            let combined = visibleEntries[idx].text + delta
            if combined.contains("\n\n") {
                let parts = combined.components(separatedBy: "\n\n")
                let first = parts[0].trimmingCharacters(in: .whitespacesAndNewlines)
                if !first.isEmpty {
                    visibleEntries[idx].text = first
                }
                // Paragraph `idx` is complete; leave `expiresAt = nil` until `finishTurn` schedules clocks.
                visibleEntries[idx].isStreaming = false
                for part in parts.dropFirst() {
                    let clean = String(part.drop(while: { $0 == "\n" || $0 == "\r" }))
                    if !clean.isEmpty {
                        appendVisible(AnswerEntry(
                            id: UUID(),
                            turnID: turnID,
                            prompt: prompt,
                            text: clean,
                            isStreaming: true,
                            createdAt: now,
                            expiresAt: nil
                        ))
                    }
                }
            } else {
                visibleEntries[idx].text = combined
            }
            return
        }

        guard !delta.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let trimmedStart = String(delta.drop(while: { $0 == "\n" || $0 == "\r" }))
        guard !trimmedStart.isEmpty else { return }
        let isFirstForTurn = !visibleEntries.contains(where: { $0.turnID == turnID })
        appendVisible(AnswerEntry(
            id: isFirstForTurn ? turnID : UUID(),
            turnID: turnID,
            prompt: prompt,
            text: trimmedStart,
            isStreaming: true,
            createdAt: now,
            expiresAt: nil
        ))
    }

    /// Finalizes `turnID`'s reply into readable blocks with staggered top-to-bottom reading lifetimes,
    /// reusing existing streamed block IDs in place so completion causes zero visual flash.
    @discardableResult
    public mutating func finishTurn(turnID: UUID, prompt: String, finalText: String, now: Date = Date()) -> AnswerEntry? {
        let trimmed = finalText.trimmingCharacters(in: .whitespacesAndNewlines)
        let existingIndices = visibleEntries.indices.filter { visibleEntries[$0].turnID == turnID }

        if trimmed.isEmpty {
            for idx in existingIndices.reversed() {
                if visibleEntries[idx].text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    visibleEntries.remove(at: idx)
                }
            }
            let remainingIndices = visibleEntries.indices.filter { visibleEntries[$0].turnID == turnID }
            guard !remainingIndices.isEmpty else { return nil }
            var cursor = max(now, latestScheduledExpiry(excludingTurnID: turnID) ?? now)
            for idx in remainingIndices {
                visibleEntries[idx].isStreaming = false
                cursor = cursor.addingTimeInterval(Self.readingDuration(for: visibleEntries[idx].text))
                visibleEntries[idx].expiresAt = cursor
            }
            return visibleEntries[remainingIndices.last!]
        }

        let blocks = Self.splitReadableBlocks(trimmed)
        let preservedIDs = existingIndices.map { visibleEntries[$0].id }
        var cursor = max(now, latestScheduledExpiry(excludingTurnID: turnID) ?? now)

        if let firstIdx = existingIndices.first {
            // Replace existing streaming blocks in place while preserving their UUIDs to avoid transition churn.
            let existingRangeCount = existingIndices.count
            let newEntries: [AnswerEntry] = blocks.enumerated().map { i, blockText in
                cursor = cursor.addingTimeInterval(Self.readingDuration(for: blockText))
                let stableID = (i < preservedIDs.count) ? preservedIDs[i] : UUID()
                return AnswerEntry(
                    id: stableID,
                    turnID: turnID,
                    prompt: prompt,
                    text: blockText,
                    isStreaming: false,
                    createdAt: now,
                    expiresAt: cursor
                )
            }
            if existingIndices == Array(firstIdx..<(firstIdx + existingRangeCount)) {
                visibleEntries.replaceSubrange(firstIdx..<(firstIdx + existingRangeCount), with: newEntries)
            } else {
                for idx in existingIndices.reversed() { visibleEntries.remove(at: idx) }
                visibleEntries.append(contentsOf: newEntries)
            }
            if visibleEntries.count > capacity {
                visibleEntries.removeFirst(visibleEntries.count - capacity)
            }
            return visibleEntries.last(where: { $0.turnID == turnID })
        }

        for (i, blockText) in blocks.enumerated() {
            cursor = cursor.addingTimeInterval(Self.readingDuration(for: blockText))
            appendVisible(AnswerEntry(
                id: (i == 0) ? turnID : UUID(),
                turnID: turnID,
                prompt: prompt,
                text: blockText,
                isStreaming: false,
                createdAt: now,
                expiresAt: cursor
            ))
        }
        return visibleEntries.last
    }

    /// Marks any in-flight streaming entries for `turnID` as no longer streaming (e.g. on cancel/error),
    /// giving whatever partial text arrived a normal reading lifetime rather than vanishing it abruptly.
    public mutating func stopStreaming(turnID: UUID, now: Date = Date()) {
        let matching = visibleEntries.indices.filter { visibleEntries[$0].turnID == turnID && visibleEntries[$0].isStreaming }
        guard !matching.isEmpty else { return }
        var cursor = max(now, latestScheduledExpiry(excludingTurnID: turnID) ?? now)
        for idx in matching.reversed() {
            if visibleEntries[idx].text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                visibleEntries.remove(at: idx)
            }
        }
        for idx in visibleEntries.indices where visibleEntries[idx].turnID == turnID && visibleEntries[idx].isStreaming {
            visibleEntries[idx].isStreaming = false
            cursor = cursor.addingTimeInterval(Self.readingDuration(for: visibleEntries[idx].text))
            visibleEntries[idx].expiresAt = cursor
        }
    }

    /// Removes completed blocks whose reading lifetime has elapsed. Returns `true` if anything changed.
    @discardableResult
    public mutating func pruneExpired(at now: Date = Date()) -> Bool {
        guard !visibleEntries.isEmpty else { return false }
        let snapshotBefore = visibleEntries
        visibleEntries.removeAll { entry in
            guard !entry.isStreaming, let exp = entry.expiresAt else { return false }
            return exp <= now
        }
        let changed = visibleEntries.count != snapshotBefore.count
        if changed && visibleEntries.isEmpty {
            lastDismissedEntries = snapshotBefore
        }
        return changed
    }

    /// Pushes all active expiration timestamps forward (used while pointer hovers over the panel).
    public mutating func shiftExpirations(by seconds: TimeInterval) {
        guard seconds > 0 else { return }
        for idx in visibleEntries.indices {
            if let exp = visibleEntries[idx].expiresAt {
                visibleEntries[idx].expiresAt = exp.addingTimeInterval(seconds)
            }
        }
    }

    public mutating func dismiss() {
        if !visibleEntries.isEmpty {
            lastDismissedEntries = visibleEntries
            visibleEntries.removeAll()
        }
    }

    public mutating func reopenLatest(now: Date = Date()) {
        guard visibleEntries.isEmpty, !lastDismissedEntries.isEmpty else { return }
        var cursor = now
        visibleEntries = lastDismissedEntries.map { entry in
            var copy = entry
            copy.isStreaming = false
            cursor = cursor.addingTimeInterval(Self.readingDuration(for: copy.text))
            copy.expiresAt = cursor
            return copy
        }
    }

    /// Splits a reply into natural reading chunks (paragraphs on blank lines; dense multi-line
    /// lists without blank lines split every ~4 lines) so long replies shrink smoothly block-by-block.
    public static func splitReadableBlocks(_ raw: String) -> [String] {
        let normalized = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return [] }

        var paragraphs: [String] = []
        var currentLines: [String] = []
        for line in normalized.components(separatedBy: "\n") {
            if line.trimmingCharacters(in: .whitespaces).isEmpty {
                if !currentLines.isEmpty {
                    paragraphs.append(currentLines.joined(separator: "\n"))
                    currentLines.removeAll()
                }
            } else {
                currentLines.append(line)
            }
        }
        if !currentLines.isEmpty {
            paragraphs.append(currentLines.joined(separator: "\n"))
        }

        // Subdivide dense blocks (> 5 lines) into ~3-4 line chunks so the panel shrinks progressively.
        var out: [String] = []
        for para in paragraphs {
            let lines = para.components(separatedBy: "\n")
            if lines.count <= 5 {
                out.append(para)
            } else {
                var i = 0
                while i < lines.count {
                    let end = min(i + 3, lines.count)
                    out.append(lines[i..<end].joined(separator: "\n"))
                    i = end
                }
            }
        }
        return out
    }

    /// Comfortable reading-time lifetime for one text block (~240 WPM + brief settle buffer).
    public static func readingDuration(for text: String) -> TimeInterval {
        let words = text.split(whereSeparator: \.isWhitespace).count
        let raw = Double(words) / 4.0 + 1.8
        return min(max(raw, 4.0), 12.0)
    }

    private func latestScheduledExpiry(excludingTurnID: UUID) -> Date? {
        visibleEntries
            .filter { $0.turnID != excludingTurnID }
            .compactMap(\.expiresAt)
            .max()
    }

    private mutating func appendVisible(_ entry: AnswerEntry) {
        visibleEntries.append(entry)
        if visibleEntries.count > capacity {
            visibleEntries.removeFirst(visibleEntries.count - capacity)
        }
    }
}

// MARK: - Durable Markdown Reply Log

/// Appends completed non-empty replies to `~/Library/Logs/ctrl/replies.md` so important
/// answers are never lost when the floating HUD is dismissed or superseded.
public final class ReplyLogWriter: @unchecked Sendable {
    public static var defaultLogURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/ctrl/replies.md")
    }

    public let fileURL: URL
    public var enabled: Bool
    private let lock = NSLock()
    private let dateFormatter: DateFormatter

    public init(
        fileURL: URL = ReplyLogWriter.defaultLogURL,
        enabled: Bool = !CtrlLogger.isRunningUnderXCTest
    ) {
        self.fileURL = fileURL
        self.enabled = enabled
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyy-MM-dd HH:mm:ss"
        self.dateFormatter = df
    }

    public func append(prompt: String, reply: String, at date: Date = Date()) throws {
        guard enabled else { return }
        let trimmedReply = reply.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedReply.isEmpty else { return }

        let cleanPrompt = prompt
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        let heading = cleanPrompt.isEmpty ? "(reply)" : String(cleanPrompt.prefix(160))

        lock.lock()
        defer { lock.unlock() }

        let ts = dateFormatter.string(from: date)
        let block = "## \(ts) — \(heading)\n\n\(trimmedReply)\n\n---\n\n"
        guard let data = block.data(using: .utf8) else { return }

        let fm = FileManager.default
        let dir = fileURL.deletingLastPathComponent()
        if !fm.fileExists(atPath: dir.path) {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        if fm.fileExists(atPath: fileURL.path) {
            let fh = try FileHandle(forWritingTo: fileURL)
            defer { try? fh.close() }
            try fh.seekToEnd()
            try fh.write(contentsOf: data)
        } else {
            try data.write(to: fileURL, options: .atomic)
        }
    }
}
