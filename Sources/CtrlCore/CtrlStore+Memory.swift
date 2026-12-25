import Foundation
import SQLite3

/// A message of the running conversation as it is saved, in the coding of whoever saves it.
public struct SavedMessage: Equatable, Sendable {
    public var at: Double
    public var json: String

    public init(at: Double, json: String) {
        self.at = at
        self.json = json
    }
}

public struct SavedConversation: Equatable, Sendable {
    /// What goes with the messages, in the coding of whoever saves it.
    public var state: String
    public var messages: [SavedMessage]
    /// When it last changed.
    public var savedAt: Double
    /// When ctrl quit, unless it went without a chance to say so.
    public var closedAt: Double?
}

/// What ctrl wrote down about a stretch of the conversation.
public struct JournalEntry: Codable, Equatable, Sendable, Identifiable {
    public var id: Int64
    public var startedAt: Double
    public var endedAt: Double
    public var text: String

    public init(id: Int64 = 0, startedAt: Double, endedAt: Double, text: String) {
        self.id = id
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.text = text
    }
}

/// A tool call in the permanent record.
public struct RecordedCall: Codable, Equatable, Sendable {
    public var id: String
    public var name: String
    public var arguments: String

    public init(id: String, name: String, arguments: String) {
        self.id = id
        self.name = name
        self.arguments = arguments
    }
}

/// Something found in the journal or in the record of what was said and done.
public struct Recollection: Equatable, Sendable {
    /// `j3` for a journal entry, `m120` for a message.
    public var ref: String
    /// When it began, and when it ended. The same for a message.
    public var since: Double
    public var at: Double
    /// `journal`, `user`, `ctrl`, or `result of <tool>`.
    public var who: String
    public var text: String
}

public struct RereadPart: Equatable, Sendable {
    public var messages: [Recollection]
    /// Where to read from for what came before and after.
    public var earlier: String?
    public var later: String?
}

// MARK: - The Conversation

extension CtrlStore {
    public func loadConversation() throws -> SavedConversation? {
        lock.lock()
        defer { lock.unlock() }
        var found: SavedConversation?
        try rows("SELECT state, saved_at, closed_at FROM thread_state WHERE id = 1") { row in
            found = SavedConversation(
                state: requiredText(row, 0), messages: [], savedAt: sqlite3_column_double(row, 1),
                closedAt: sqlite3_column_type(row, 2) == SQLITE_NULL ? nil : sqlite3_column_double(row, 2)
            )
        }
        guard found != nil else { return nil }
        try rows("SELECT at, message FROM live_messages ORDER BY position") { row in
            found?.messages.append(SavedMessage(at: sqlite3_column_double(row, 0), json: requiredText(row, 1)))
        }
        return found
    }

    /// Saves the conversation from the message at `position` on. The ones before it stay as they were saved.
    public func saveConversation(state: String, from position: Int, messages: [SavedMessage], at now: Date) throws {
        lock.lock()
        defer { lock.unlock() }
        try inTransaction {
            try run("DELETE FROM live_messages WHERE position >= ?") { sqlite3_bind_int64($0, 1, Int64(position)) }
            for (offset, message) in messages.enumerated() {
                try run("INSERT INTO live_messages(position, at, message) VALUES(?, ?, ?)") { row in
                    sqlite3_bind_int64(row, 1, Int64(position + offset))
                    sqlite3_bind_double(row, 2, message.at)
                    bindText(row, 3, message.json)
                }
            }
            try run("""
            INSERT INTO thread_state(id, state, saved_at) VALUES(1, ?, ?)
            ON CONFLICT(id) DO UPDATE SET state = excluded.state, saved_at = excluded.saved_at
            """) { row in
                bindText(row, 1, state)
                sqlite3_bind_double(row, 2, now.timeIntervalSince1970)
            }
        }
    }

    /// Notes when ctrl quit, or with nil that it is running.
    public func setConversationClosed(at date: Date?) throws {
        lock.lock()
        defer { lock.unlock() }
        try run("UPDATE thread_state SET closed_at = ? WHERE id = 1") { row in
            if let date { sqlite3_bind_double(row, 1, date.timeIntervalSince1970) } else { sqlite3_bind_null(row, 1) }
        }
    }
}

// MARK: - The Journal

extension CtrlStore {
    @discardableResult
    public func addJournalEntry(_ text: String, from start: Double, to end: Double) throws -> JournalEntry {
        lock.lock()
        defer { lock.unlock() }
        var entry = JournalEntry(startedAt: start, endedAt: end, text: text)
        try inTransaction { entry.id = try insertJournalEntry(entry) }
        return entry
    }

    /// Entries about what began before `time`, oldest first.
    public func journal(before time: Double = .infinity) throws -> [JournalEntry] {
        lock.lock()
        defer { lock.unlock() }
        var entries: [JournalEntry] = []
        try rows(
            "SELECT id, started_at, ended_at, text FROM journal WHERE started_at < ? ORDER BY ended_at, id",
            bind: { sqlite3_bind_double($0, 1, time) }
        ) { entries.append(readJournalEntry($0)) }
        return entries
    }

    /// The newest entries, or the best matches for `query`.
    public func searchJournal(_ query: String, limit: Int) throws -> [JournalEntry] {
        guard !Self.searchTerms(in: query).isEmpty else { return try journal().reversed().prefix(limit).map { $0 } }
        let found = try recall(query, in: .journal, limit: limit)
        let entries = Dictionary(uniqueKeysWithValues: try journal().map { ("j\($0.id)", $0) })
        return found.compactMap { entries[$0.ref] }
    }

    private func insertJournalEntry(_ entry: JournalEntry) throws -> Int64 {
        try run("INSERT INTO journal(started_at, ended_at, text) VALUES(?, ?, ?)") { row in
            sqlite3_bind_double(row, 1, entry.startedAt)
            sqlite3_bind_double(row, 2, entry.endedAt)
            bindText(row, 3, entry.text)
        }
        let id = sqlite3_last_insert_rowid(db)
        try addToRecall(entry.text, ref: "j\(id)", who: Self.journalName, since: entry.startedAt, at: entry.endedAt)
        return id
    }

    private func readJournalEntry(_ row: OpaquePointer) -> JournalEntry {
        JournalEntry(
            id: sqlite3_column_int64(row, 0), startedAt: sqlite3_column_double(row, 1),
            endedAt: sqlite3_column_double(row, 2), text: requiredText(row, 3)
        )
    }
}

// MARK: - Finding Things Again

extension CtrlStore {
    public enum RecallScope: Sendable { case everything, journal }

    private static let journalName = "journal"

    /// Best matches first: everything that has all the words, or else whatever has any of them.
    /// - Parameter turn: Leaves out this message and later ones, such as the request that is asking.
    public func recall(
        _ query: String, in scope: RecallScope = .everything, from start: Double = 0, to end: Double = .infinity,
        before turn: Int64 = .max, limit: Int
    ) throws -> [Recollection] {
        let terms = Self.searchTerms(in: query)
        guard !terms.isEmpty else { return [] }
        lock.lock()
        defer { lock.unlock() }

        func matches(_ expression: String) throws -> [Recollection] {
            var found: [Recollection] = []
            try rows("""
            SELECT ref, since, at, who, text, snippet(recall, 0, '', '', '…', 48) FROM recall
            WHERE recall MATCH ? AND at >= ? AND since <= ?
              AND (who = '\(Self.journalName)' OR (? AND CAST(substr(ref, 2) AS INTEGER) < ?))
            ORDER BY rank, at DESC LIMIT ?
            """, bind: { row in
                bindText(row, 1, expression)
                sqlite3_bind_double(row, 2, start)
                sqlite3_bind_double(row, 3, end)
                sqlite3_bind_int(row, 4, scope == .everything ? 1 : 0)
                sqlite3_bind_int64(row, 5, turn)
                sqlite3_bind_int(row, 6, Int32(limit))
            }) { row in
                let who = requiredText(row, 3)
                found.append(Recollection(
                    ref: requiredText(row, 0), since: sqlite3_column_double(row, 1), at: sqlite3_column_double(row, 2), who: who,
                    text: requiredText(row, who == Self.journalName ? 4 : 5)
                ))
            }
            return found
        }
        let quoted = terms.map { "\"\($0)\"*" }
        let all = try matches(quoted.joined(separator: " "))
        return all.isEmpty && terms.count > 1 ? try matches(quoted.joined(separator: " OR ")) : all
    }

    /// What there is from a stretch of time, oldest first: journal entries, then what the user said since the last one.
    /// Only the newest `limit` of it, if there is more.
    public func browse(from start: Double, to end: Double, before turn: Int64 = .max, limit: Int) throws -> [Recollection] {
        lock.lock()
        defer { lock.unlock() }
        var found: [Recollection] = []
        try rows("""
        SELECT ref, since, at, who, text FROM recall
        WHERE at >= ? AND since <= ? AND (who = '\(Self.journalName)' OR (
            who = 'user' AND at > (SELECT COALESCE(MAX(ended_at), 0) FROM journal) AND CAST(substr(ref, 2) AS INTEGER) < ?))
        ORDER BY at DESC LIMIT ?
        """, bind: { row in
            sqlite3_bind_double(row, 1, start)
            sqlite3_bind_double(row, 2, end)
            sqlite3_bind_int64(row, 3, turn)
            sqlite3_bind_int(row, 4, Int32(limit))
        }) { row in
            found.append(Recollection(
                ref: requiredText(row, 0), since: sqlite3_column_double(row, 1), at: sqlite3_column_double(row, 2),
                who: requiredText(row, 3), text: requiredText(row, 4)
            ))
        }
        return found.reversed()
    }

    /// The conversation from a message or the start of a journal entry on, as much as fits. A message in the middle of a
    /// request is read from where that request began. Nil if there is nothing under that ref.
    public func reread(from ref: String, characters: Int) throws -> RereadPart? {
        lock.lock()
        defer { lock.unlock() }
        guard let start = try firstTurn(of: ref) else { return nil }

        var part = RereadPart(messages: [])
        var left = characters
        try rows("SELECT id, role, content, tool_calls_json, tool_name, created_at FROM turns WHERE id >= ? ORDER BY id LIMIT 400", bind: {
            sqlite3_bind_int64($0, 1, start)
        }) { row in
            guard part.later == nil else { return }
            let id = sqlite3_column_int64(row, 0)
            let role = requiredText(row, 1)
            let text = role == "tool"
                ? String(requiredText(row, 2).prefix(Self.resultCharacters))
                : Self.gist(role: role, content: optionalText(row, 2), callsJSON: optionalText(row, 3))
            guard !text.isEmpty else { return }
            guard part.messages.isEmpty || left >= text.count else { return part.later = "m\(id)" }
            left -= text.count
            let at = sqlite3_column_double(row, 5)
            part.messages.append(Recollection(
                ref: "m\(id)", since: at, at: at,
                who: role == "tool" ? "result of \(requiredText(row, 4))" : Self.name(forRole: role), text: text
            ))
        }
        var before: [Int64] = []
        try rows("SELECT CAST(substr(ref, 2) AS INTEGER) FROM recall WHERE who = 'user' AND CAST(substr(ref, 2) AS INTEGER) < ? ORDER BY 1 DESC LIMIT 5", bind: {
            sqlite3_bind_int64($0, 1, start)
        }) { before.append(sqlite3_column_int64($0, 0)) }
        part.earlier = before.last.map { "m\($0)" }
        return part
    }

    /// How much of a tool's result is shown when reading back.
    private static let resultCharacters = 400

    private func firstTurn(of ref: String) throws -> Int64? {
        guard let kind = ref.first, let number = Int64(ref.dropFirst()) else { return nil }
        var found: Int64?
        switch kind {
        case "j":
            try rows("""
            SELECT turns.id FROM journal JOIN turns ON turns.created_at >= journal.started_at
            WHERE journal.id = ? ORDER BY turns.id LIMIT 1
            """, bind: { sqlite3_bind_int64($0, 1, number) }) { found = sqlite3_column_int64($0, 0) }
        case "m":
            try rows("SELECT id FROM turns WHERE id = ?", bind: { sqlite3_bind_int64($0, 1, number) }) { found = sqlite3_column_int64($0, 0) }
            guard found != nil else { return nil }
            try rows("""
            SELECT MAX(CAST(substr(ref, 2) AS INTEGER)) FROM recall WHERE who = 'user' AND CAST(substr(ref, 2) AS INTEGER) <= ?
            """, bind: { sqlite3_bind_int64($0, 1, number) }) { row in
                if sqlite3_column_type(row, 0) != SQLITE_NULL { found = sqlite3_column_int64(row, 0) }
            }
        default: return nil
        }
        return found
    }

    func addToRecall(_ text: String, ref: String, who: String, since: Double? = nil, at: Double) throws {
        guard !text.isEmpty else { return }
        try run("INSERT INTO recall(text, ref, who, since, at) VALUES(?, ?, ?, ?, ?)") { row in
            bindText(row, 1, text)
            bindText(row, 2, ref)
            bindText(row, 3, who)
            sqlite3_bind_double(row, 4, since ?? at)
            sqlite3_bind_double(row, 5, at)
        }
    }

    static func name(forRole role: String) -> String { role == "assistant" ? "ctrl" : role }

    private static func searchTerms(in query: String) -> [String] {
        query.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
    }

    /// What was said or done in a recorded message, without what was on the screen or came out of a tool.
    static func gist(role: String, content: String?, callsJSON: String?) -> String {
        let content = (content ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        switch role {
        case "user":
            return UserWords.words(inMessage: content) ?? (madeByCtrl.contains { content.hasPrefix($0) } ? "" : content)
        case "assistant":
            let calls = callsJSON.flatMap { try? JSONDecoder().decode([RecordedCall].self, from: Data($0.utf8)) } ?? []
            return ([content] + calls.map { "\($0.name) \($0.arguments)" }).filter { !$0.isEmpty }.joined(separator: "\n")
        default:
            return ""
        }
    }

    /// How messages begin that go to the model under the user's name without being the user's words.
    private static let madeByCtrl = ["Time: ", "[Screenshot ", "[Auto-screenshot ", "[Refreshed Screenshot ", "<background_result", "System note:"]
}

// MARK: - Version 5

extension CtrlStore {
    /// The conversation, the journal and one search index over everything replace the summaries of separate threads,
    /// which become the first journal entries.
    func migrateV4ToV5() throws {
        try exec("""
        CREATE TABLE live_messages (position INTEGER PRIMARY KEY, at REAL NOT NULL, message TEXT NOT NULL);
        CREATE TABLE thread_state (
            id INTEGER PRIMARY KEY CHECK (id = 1),
            state TEXT NOT NULL,
            saved_at REAL NOT NULL,
            closed_at REAL
        );
        CREATE TABLE journal (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            started_at REAL NOT NULL,
            ended_at REAL NOT NULL,
            text TEXT NOT NULL
        );
        CREATE VIRTUAL TABLE recall USING fts5(text, ref UNINDEXED, who UNINDEXED, since UNINDEXED, at UNINDEXED, tokenize = 'porter unicode61');
        """)

        var turns: [(id: Int64, role: String, text: String, at: Double)] = []
        try rows("SELECT id, role, content, tool_calls_json, created_at FROM turns WHERE role IN ('user', 'assistant') ORDER BY id") { row in
            let role = requiredText(row, 1)
            turns.append((
                sqlite3_column_int64(row, 0), role,
                Self.gist(role: role, content: optionalText(row, 2), callsJSON: optionalText(row, 3)), sqlite3_column_double(row, 4)
            ))
        }
        for turn in turns { try addToRecall(turn.text, ref: "m\(turn.id)", who: Self.name(forRole: turn.role), at: turn.at) }

        for entry in try entriesFromOldThreads().sorted(by: { $0.endedAt < $1.endedAt }) { _ = try insertJournalEntry(entry) }
        try exec("DROP TABLE history_fts;")
    }

    private func entriesFromOldThreads() throws -> [JournalEntry] {
        struct Old {
            var createdAt: Double
            var summary: String?
            var requests: [String] = []
            var apps: [String] = []
            var times: [Double] = []
            var notes: [String] = []
        }
        var threads: [String: Old] = [:]
        try rows("SELECT id, created_at, CASE WHEN summary_source = 'reflected' THEN summary END FROM threads") { row in
            threads[requiredText(row, 0)] = Old(createdAt: sqlite3_column_double(row, 1), summary: optionalText(row, 2))
        }
        try rows("SELECT thread_id, user_text, front_app, created_at FROM traces ORDER BY created_at") { row in
            let id = requiredText(row, 0)
            let at = sqlite3_column_double(row, 3)
            var thread = threads[id] ?? Old(createdAt: at)
            thread.requests.append(requiredText(row, 1).split(whereSeparator: \.isWhitespace).joined(separator: " "))
            if let app = optionalText(row, 2), !app.isEmpty, !thread.apps.contains(app) { thread.apps.append(app) }
            thread.times.append(at)
            threads[id] = thread
        }
        var entries: [JournalEntry] = []
        try rows("SELECT summary, apps, thread_id, created_at FROM history_fts ORDER BY created_at") { row in
            let summary = requiredText(row, 0)
            let apps = requiredText(row, 1)
            let id = requiredText(row, 2)
            let at = sqlite3_column_double(row, 3)
            let note = apps.isEmpty ? summary : "\(summary) (\(apps))"
            guard let thread = threads[id] else { return entries.append(JournalEntry(startedAt: at, endedAt: at, text: note)) }
            if thread.summary != nil, summary != thread.summary { threads[id]?.notes.append(note) }
        }

        for thread in threads.values {
            var text = ([thread.summary ?? ""] + thread.notes.map { "- \($0)" }).filter { !$0.isEmpty }.joined(separator: "\n")
            if text.isEmpty {
                let requests = thread.requests.filter { !$0.isEmpty }.map { "- \($0.prefix(300))" }
                guard !requests.isEmpty else { continue }
                let place = thread.apps.isEmpty ? "" : " (in \(thread.apps.joined(separator: ", ")))"
                text = "The user said\(place):\n\(requests.joined(separator: "\n"))"
            }
            entries.append(JournalEntry(
                startedAt: thread.times.first ?? thread.createdAt, endedAt: thread.times.last ?? thread.createdAt, text: text
            ))
        }
        return entries
    }

    /// Copies the database next to itself before its layout changes, as the way back to an older build.
    func backUp(version: Int32) throws {
        let now = DateFormatter()
        now.locale = Locale(identifier: "en_US_POSIX")
        now.dateFormat = "yyyyMMdd-HHmmss-SSS"
        let file = URL(fileURLWithPath: path)
        let copy = file.deletingPathExtension().path + "-v\(version)-\(now.string(from: Date())).\(file.pathExtension)"
        try run("VACUUM INTO ?") { bindText($0, 1, copy) }
        CtrlLogger.shared.info("db", "Copied the database to \(copy) before updating it")
    }
}

// MARK: - Running SQL

extension CtrlStore {
    /// Fails if reading stops before the last row.
    func rows(_ sql: String, bind: (OpaquePointer) -> Void = { _ in }, each: (OpaquePointer) -> Void) throws {
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        bind(statement)
        var result = sqlite3_step(statement)
        while result == SQLITE_ROW {
            each(statement)
            result = sqlite3_step(statement)
        }
        guard result == SQLITE_DONE else { throw StoreError.sqlFailed(String(cString: sqlite3_errmsg(db))) }
    }

    func run(_ sql: String, bind: (OpaquePointer) -> Void = { _ in }) throws {
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        bind(statement)
        try stepDone(statement)
    }

    func inTransaction(_ body: () throws -> Void) throws {
        try exec("BEGIN IMMEDIATE;")
        do {
            try body()
            try exec("COMMIT;")
        } catch {
            _ = try? exec("ROLLBACK;")
            throw error
        }
    }
}
