import Foundation
import SQLite3

// MARK: - Store Records

public struct AppRuleRecord: Codable, Equatable, Sendable {
    public var id: Int64
    /// `nil` means a global user rule; non-nil targets a specific macOS bundle identifier.
    public var bundleID: String?
    public var ruleText: String
    public var createdAt: Double

    public init(id: Int64 = 0, bundleID: String?, ruleText: String, createdAt: Double = Date().timeIntervalSince1970) {
        self.id = id
        self.bundleID = bundleID
        self.ruleText = ruleText
        self.createdAt = createdAt
    }
}

public struct StoredTurnRecord: Codable, Equatable, Sendable {
    public var id: Int64
    public var threadID: String
    public var role: String
    public var content: String?
    public var toolCallsJSON: String?
    public var toolCallID: String?
    public var toolName: String?
    public var createdAt: Double

    public init(
        id: Int64 = 0,
        threadID: String,
        role: String,
        content: String? = nil,
        toolCallsJSON: String? = nil,
        toolCallID: String? = nil,
        toolName: String? = nil,
        createdAt: Double = Date().timeIntervalSince1970
    ) {
        self.id = id
        self.threadID = threadID
        self.role = role
        self.content = content
        self.toolCallsJSON = toolCallsJSON
        self.toolCallID = toolCallID
        self.toolName = toolName
        self.createdAt = createdAt
    }
}

public struct HotwordRecord: Codable, Equatable, Sendable {
    public var term: String
    public var source: String
    public var hits: Int
    public var lastSeen: Double
    public var pinned: Bool

    public init(term: String, source: String, hits: Int = 1, lastSeen: Double = Date().timeIntervalSince1970, pinned: Bool = false) {
        self.term = term
        self.source = source
        self.hits = hits
        self.lastSeen = lastSeen
        self.pinned = pinned
    }
}

public struct HistoryEntryRecord: Codable, Equatable, Sendable {
    public var summary: String
    public var apps: String
    public var tags: String
    public var createdAt: Double

    public init(summary: String, apps: String = "", tags: String = "", createdAt: Double = Date().timeIntervalSince1970) {
        self.summary = summary
        self.apps = apps
        self.tags = tags
        self.createdAt = createdAt
    }
}

public struct TraceRecord: Codable, Equatable, Sendable {
    public var id: String
    public var threadID: String
    public var userText: String
    public var frontApp: String?
    public var promptTokens: Int
    public var cachedTokens: Int
    public var completionTokens: Int
    public var ttftMs: Double?
    public var totalMs: Double
    public var toolCallsCount: Int
    public var status: String
    public var error: String?
    public var detailJSON: String?
    public var createdAt: Double

    public init(
        id: String = "tr_" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12).lowercased(),
        threadID: String,
        userText: String,
        frontApp: String? = nil,
        promptTokens: Int = 0,
        cachedTokens: Int = 0,
        completionTokens: Int = 0,
        ttftMs: Double? = nil,
        totalMs: Double = 0,
        toolCallsCount: Int = 0,
        status: String,
        error: String? = nil,
        detailJSON: String? = nil,
        createdAt: Double = Date().timeIntervalSince1970
    ) {
        self.id = id
        self.threadID = threadID
        self.userText = userText
        self.frontApp = frontApp
        self.promptTokens = promptTokens
        self.cachedTokens = cachedTokens
        self.completionTokens = completionTokens
        self.ttftMs = ttftMs
        self.totalMs = totalMs
        self.toolCallsCount = toolCallsCount
        self.status = status
        self.error = error
        self.detailJSON = detailJSON
        self.createdAt = createdAt
    }
}

public enum StoreError: Error, CustomStringConvertible, Sendable {
    case openFailed(String)
    case sqlFailed(String)

    public var description: String {
        switch self {
        case .openFailed(let m): return "SQLite open failed: \(m)"
        case .sqlFailed(let m): return "SQLite query failed: \(m)"
        }
    }
}

private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// Local SQLite + FTS5 persistence layer (`~/Library/Application Support/ctrl/ctrl.sqlite`).
/// Zero external dependencies; uses macOS system `libsqlite3` directly with WAL mode.
public final class CtrlStore: @unchecked Sendable {
    public static var defaultDatabaseURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/ctrl/ctrl.sqlite")
    }

    public let path: String
    private var db: OpaquePointer?
    private let lock = NSLock()

    public init(path: String = CtrlStore.defaultDatabaseURL.path) throws {
        self.path = path
        if path != ":memory:" {
            let dir = URL(fileURLWithPath: path).deletingLastPathComponent()
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        var handle: OpaquePointer?
        let rc = sqlite3_open_v2(path, &handle, SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil)
        guard rc == SQLITE_OK, let handle else {
            let msg = handle.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "code \(rc)"
            if let handle { sqlite3_close(handle) }
            throw StoreError.openFailed(msg)
        }
        self.db = handle
        try migrate()
    }

    deinit {
        if let db { sqlite3_close(db) }
    }

    // MARK: - Schema

    public static let currentSchemaVersion: Int32 = 1

    private func migrate() throws {
        // Set C-level busy_timeout immediately before any PRAGMA or DDL.
        sqlite3_busy_timeout(db, 5000)

        // Switching a brand-new database to WAL mode and running initial DDL across simultaneous
        // openers can return SQLITE_BUSY on lock upgrade even with busy_timeout set.
        // Serialize migration cleanly with BEGIN IMMEDIATE and bounded busy-retry.
        try runWithBusyRetry {
            try exec("PRAGMA journal_mode = WAL;")
            try exec("PRAGMA foreign_keys = ON;")

            let existingVersion = try readUserVersion()
            if existingVersion > Self.currentSchemaVersion {
                throw StoreError.openFailed("Database schema version \(existingVersion) is newer than supported version \(Self.currentSchemaVersion)")
            }
            if existingVersion == Self.currentSchemaVersion {
                return
            }

            try exec("BEGIN IMMEDIATE;")
            do {
                let versionInTx = try readUserVersion()
                if versionInTx < Self.currentSchemaVersion {
                    try exec("""
                    CREATE TABLE IF NOT EXISTS profile (
                        id INTEGER PRIMARY KEY CHECK (id = 1),
                        text TEXT NOT NULL,
                        updated_at REAL NOT NULL
                    );

                    CREATE TABLE IF NOT EXISTS app_rules (
                        id INTEGER PRIMARY KEY AUTOINCREMENT,
                        bundle_id TEXT,
                        rule_text TEXT NOT NULL,
                        created_at REAL NOT NULL
                    );
                    CREATE INDEX IF NOT EXISTS idx_app_rules_bundle ON app_rules(bundle_id);

                    CREATE TABLE IF NOT EXISTS threads (
                        id TEXT PRIMARY KEY,
                        created_at REAL NOT NULL,
                        updated_at REAL NOT NULL,
                        summary TEXT
                    );

                    CREATE TABLE IF NOT EXISTS turns (
                        id INTEGER PRIMARY KEY AUTOINCREMENT,
                        thread_id TEXT NOT NULL,
                        role TEXT NOT NULL,
                        content TEXT,
                        tool_calls_json TEXT,
                        tool_call_id TEXT,
                        tool_name TEXT,
                        created_at REAL NOT NULL
                    );
                    CREATE INDEX IF NOT EXISTS idx_turns_thread ON turns(thread_id, id);

                    CREATE TABLE IF NOT EXISTS hotwords (
                        term TEXT PRIMARY KEY COLLATE NOCASE,
                        source TEXT NOT NULL,
                        hits INTEGER NOT NULL DEFAULT 1,
                        last_seen REAL NOT NULL,
                        pinned INTEGER NOT NULL DEFAULT 0
                    );

                    CREATE VIRTUAL TABLE IF NOT EXISTS history_fts USING fts5(
                        summary,
                        apps,
                        tags,
                        created_at UNINDEXED
                    );

                    CREATE TABLE IF NOT EXISTS traces (
                        id TEXT PRIMARY KEY,
                        thread_id TEXT NOT NULL,
                        user_text TEXT NOT NULL,
                        front_app TEXT,
                        prompt_tokens INTEGER NOT NULL DEFAULT 0,
                        cached_tokens INTEGER NOT NULL DEFAULT 0,
                        completion_tokens INTEGER NOT NULL DEFAULT 0,
                        ttft_ms REAL,
                        total_ms REAL NOT NULL DEFAULT 0,
                        tool_calls_count INTEGER NOT NULL DEFAULT 0,
                        status TEXT NOT NULL,
                        error TEXT,
                        detail_json TEXT,
                        created_at REAL NOT NULL
                    );
                    CREATE INDEX IF NOT EXISTS idx_traces_created ON traces(created_at DESC);
                    PRAGMA user_version = \(Self.currentSchemaVersion);
                    """)
                }
                try exec("COMMIT;")
            } catch {
                _ = try? exec("ROLLBACK;")
                throw error
            }
        }
    }

    private func runWithBusyRetry(_ body: () throws -> Void) throws {
        var attempt = 0
        while true {
            do {
                try body()
                return
            } catch let StoreError.sqlFailed(msg) where (msg.contains("locked") || msg.contains("busy")) && attempt < 10 {
                attempt += 1
                usleep(useconds_t(10_000 * attempt))
            }
        }
    }

    public func readUserVersion() throws -> Int32 {
        let stmt = try prepare("PRAGMA user_version;")
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return 0 }
        return sqlite3_column_int(stmt, 0)
    }

    // MARK: - Profile (Settings-Managed)

    public func loadProfile() throws -> String {
        lock.lock()
        defer { lock.unlock() }
        let stmt = try prepare("SELECT text FROM profile WHERE id = 1")
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW, let cstr = sqlite3_column_text(stmt, 0) else {
            return ""
        }
        return String(cString: cstr)
    }

    public func saveProfile(_ text: String) throws {
        lock.lock()
        defer { lock.unlock() }
        let stmt = try prepare("""
        INSERT INTO profile(id, text, updated_at) VALUES(1, ?, ?)
        ON CONFLICT(id) DO UPDATE SET text = excluded.text, updated_at = excluded.updated_at
        """)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, text)
        sqlite3_bind_double(stmt, 2, Date().timeIntervalSince1970)
        try stepDone(stmt)
    }

    // MARK: - App Rules

    @discardableResult
    public func addAppRule(bundleID: String?, ruleText: String) throws -> Int64 {
        lock.lock()
        defer { lock.unlock() }
        let stmt = try prepare("INSERT INTO app_rules(bundle_id, rule_text, created_at) VALUES(?, ?, ?)")
        defer { sqlite3_finalize(stmt) }
        bindOptionalText(stmt, 1, bundleID)
        bindText(stmt, 2, ruleText)
        sqlite3_bind_double(stmt, 3, Date().timeIntervalSince1970)
        try stepDone(stmt)
        return sqlite3_last_insert_rowid(db)
    }

    public func listAppRules(bundleID: String? = nil, globalOnly: Bool = false) throws -> [AppRuleRecord] {
        lock.lock()
        defer { lock.unlock() }
        let sql: String
        if globalOnly {
            sql = "SELECT id, bundle_id, rule_text, created_at FROM app_rules WHERE bundle_id IS NULL ORDER BY id ASC"
        } else if bundleID != nil {
            sql = "SELECT id, bundle_id, rule_text, created_at FROM app_rules WHERE bundle_id = ? ORDER BY id ASC"
        } else {
            sql = "SELECT id, bundle_id, rule_text, created_at FROM app_rules ORDER BY id ASC"
        }
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        if let bundleID, !globalOnly {
            bindText(stmt, 1, bundleID)
        }
        var out: [AppRuleRecord] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append(AppRuleRecord(
                id: sqlite3_column_int64(stmt, 0),
                bundleID: optionalText(stmt, 1),
                ruleText: requiredText(stmt, 2),
                createdAt: sqlite3_column_double(stmt, 3)
            ))
        }
        return out
    }

    public func deleteAppRule(id: Int64) throws {
        lock.lock()
        defer { lock.unlock() }
        let stmt = try prepare("DELETE FROM app_rules WHERE id = ?")
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, id)
        try stepDone(stmt)
    }

    // MARK: - Threads & Turns

    public func ensureThread(id: String, summary: String? = nil) throws {
        lock.lock()
        defer { lock.unlock() }
        let now = Date().timeIntervalSince1970
        let stmt = try prepare("""
        INSERT INTO threads(id, created_at, updated_at, summary) VALUES(?, ?, ?, ?)
        ON CONFLICT(id) DO UPDATE SET updated_at = excluded.updated_at, summary = COALESCE(excluded.summary, threads.summary)
        """)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, id)
        sqlite3_bind_double(stmt, 2, now)
        sqlite3_bind_double(stmt, 3, now)
        bindOptionalText(stmt, 4, summary)
        try stepDone(stmt)
    }

    public func appendTurn(_ turn: StoredTurnRecord) throws {
        lock.lock()
        defer { lock.unlock() }
        let stmt = try prepare("""
        INSERT INTO turns(thread_id, role, content, tool_calls_json, tool_call_id, tool_name, created_at)
        VALUES(?, ?, ?, ?, ?, ?, ?)
        """)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, turn.threadID)
        bindText(stmt, 2, turn.role)
        bindOptionalText(stmt, 3, turn.content)
        bindOptionalText(stmt, 4, turn.toolCallsJSON)
        bindOptionalText(stmt, 5, turn.toolCallID)
        bindOptionalText(stmt, 6, turn.toolName)
        sqlite3_bind_double(stmt, 7, turn.createdAt)
        try stepDone(stmt)
    }

    public func loadTurns(threadID: String) throws -> [StoredTurnRecord] {
        lock.lock()
        defer { lock.unlock() }
        let stmt = try prepare("""
        SELECT id, thread_id, role, content, tool_calls_json, tool_call_id, tool_name, created_at
        FROM turns WHERE thread_id = ? ORDER BY id ASC
        """)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, threadID)
        var out: [StoredTurnRecord] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append(StoredTurnRecord(
                id: sqlite3_column_int64(stmt, 0),
                threadID: requiredText(stmt, 1),
                role: requiredText(stmt, 2),
                content: optionalText(stmt, 3),
                toolCallsJSON: optionalText(stmt, 4),
                toolCallID: optionalText(stmt, 5),
                toolName: optionalText(stmt, 6),
                createdAt: sqlite3_column_double(stmt, 7)
            ))
        }
        return out
    }

    // MARK: - Hotwords

    public func upsertHotword(term: String, source: String, pinned: Bool = false) throws {
        let trimmed = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        let stmt = try prepare("""
        INSERT INTO hotwords(term, source, hits, last_seen, pinned) VALUES(?, ?, 1, ?, ?)
        ON CONFLICT(term) DO UPDATE SET
            hits = hotwords.hits + 1,
            last_seen = excluded.last_seen,
            pinned = MAX(hotwords.pinned, excluded.pinned),
            source = CASE WHEN hotwords.source = 'learned_stt' THEN hotwords.source ELSE excluded.source END
        """)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, trimmed)
        bindText(stmt, 2, source)
        sqlite3_bind_double(stmt, 3, Date().timeIntervalSince1970)
        sqlite3_bind_int(stmt, 4, pinned ? 1 : 0)
        try stepDone(stmt)
    }

    public func rankedHotwords(limit: Int = 95) throws -> [HotwordRecord] {
        lock.lock()
        defer { lock.unlock() }
        let stmt = try prepare("""
        SELECT term, source, hits, last_seen, pinned FROM hotwords
        ORDER BY pinned DESC, (CASE WHEN source = 'learned_stt' THEN 1 ELSE 0 END) DESC, hits DESC, last_seen DESC
        LIMIT ?
        """)
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int(stmt, 1, Int32(max(1, limit)))
        var out: [HotwordRecord] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append(HotwordRecord(
                term: requiredText(stmt, 0),
                source: requiredText(stmt, 1),
                hits: Int(sqlite3_column_int(stmt, 2)),
                lastSeen: sqlite3_column_double(stmt, 3),
                pinned: sqlite3_column_int(stmt, 4) != 0
            ))
        }
        return out
    }

    public func deleteHotword(term: String) throws {
        lock.lock()
        defer { lock.unlock() }
        let stmt = try prepare("DELETE FROM hotwords WHERE term = ?")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, term)
        try stepDone(stmt)
    }

    public func setHotwordPinned(term: String, pinned: Bool) throws {
        lock.lock()
        defer { lock.unlock() }
        let stmt = try prepare("UPDATE hotwords SET pinned = ? WHERE term = ?")
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int(stmt, 1, pinned ? 1 : 0)
        bindText(stmt, 2, term)
        try stepDone(stmt)
    }

    // MARK: - Episodic History (SQLite FTS5)

    public func insertHistory(_ entry: HistoryEntryRecord) throws {
        lock.lock()
        defer { lock.unlock() }
        let stmt = try prepare("INSERT INTO history_fts(summary, apps, tags, created_at) VALUES(?, ?, ?, ?)")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, entry.summary)
        bindText(stmt, 2, entry.apps)
        bindText(stmt, 3, entry.tags)
        sqlite3_bind_double(stmt, 4, entry.createdAt)
        try stepDone(stmt)
    }

    public func searchHistory(query: String, limit: Int = 10) throws -> [HistoryEntryRecord] {
        let tokens = query
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
        guard !tokens.isEmpty else { return [] }
        // Quote each token cleanly so punctuation/operators in natural queries never trigger FTS5 syntax errors.
        let matchExpr = tokens.map { "\"\($0)\"*" }.joined(separator: " ")

        lock.lock()
        defer { lock.unlock() }
        let stmt = try prepare("""
        SELECT summary, apps, tags, created_at FROM history_fts
        WHERE history_fts MATCH ?
        ORDER BY rank
        LIMIT ?
        """)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, matchExpr)
        sqlite3_bind_int(stmt, 2, Int32(max(1, limit)))
        var out: [HistoryEntryRecord] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append(HistoryEntryRecord(
                summary: requiredText(stmt, 0),
                apps: requiredText(stmt, 1),
                tags: requiredText(stmt, 2),
                createdAt: sqlite3_column_double(stmt, 3)
            ))
        }
        return out
    }

    // MARK: - Traces

    public func recordTrace(_ trace: TraceRecord) throws {
        lock.lock()
        defer { lock.unlock() }
        let stmt = try prepare("""
        INSERT OR REPLACE INTO traces(
            id, thread_id, user_text, front_app, prompt_tokens, cached_tokens, completion_tokens,
            ttft_ms, total_ms, tool_calls_count, status, error, detail_json, created_at
        ) VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        """)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, trace.id)
        bindText(stmt, 2, trace.threadID)
        bindText(stmt, 3, trace.userText)
        bindOptionalText(stmt, 4, trace.frontApp)
        sqlite3_bind_int(stmt, 5, Int32(trace.promptTokens))
        sqlite3_bind_int(stmt, 6, Int32(trace.cachedTokens))
        sqlite3_bind_int(stmt, 7, Int32(trace.completionTokens))
        if let ttft = trace.ttftMs {
            sqlite3_bind_double(stmt, 8, ttft)
        } else {
            sqlite3_bind_null(stmt, 8)
        }
        sqlite3_bind_double(stmt, 9, trace.totalMs)
        sqlite3_bind_int(stmt, 10, Int32(trace.toolCallsCount))
        bindText(stmt, 11, trace.status)
        bindOptionalText(stmt, 12, trace.error)
        bindOptionalText(stmt, 13, trace.detailJSON)
        sqlite3_bind_double(stmt, 14, trace.createdAt)
        try stepDone(stmt)
    }

    public func listTraces(limit: Int = 25) throws -> [TraceRecord] {
        lock.lock()
        defer { lock.unlock() }
        let stmt = try prepare("""
        SELECT id, thread_id, user_text, front_app, prompt_tokens, cached_tokens, completion_tokens,
               ttft_ms, total_ms, tool_calls_count, status, error, detail_json, created_at
        FROM traces ORDER BY created_at DESC LIMIT ?
        """)
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int(stmt, 1, Int32(max(1, limit)))
        var out: [TraceRecord] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append(readTrace(stmt))
        }
        return out
    }

    public func loadTrace(id: String) throws -> TraceRecord? {
        lock.lock()
        defer { lock.unlock() }
        let stmt = try prepare("""
        SELECT id, thread_id, user_text, front_app, prompt_tokens, cached_tokens, completion_tokens,
               ttft_ms, total_ms, tool_calls_count, status, error, detail_json, created_at
        FROM traces WHERE id = ? LIMIT 1
        """)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, id)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return readTrace(stmt)
    }

    private func readTrace(_ stmt: OpaquePointer) -> TraceRecord {
        let ttft: Double? = sqlite3_column_type(stmt, 7) == SQLITE_NULL ? nil : sqlite3_column_double(stmt, 7)
        return TraceRecord(
            id: requiredText(stmt, 0),
            threadID: requiredText(stmt, 1),
            userText: requiredText(stmt, 2),
            frontApp: optionalText(stmt, 3),
            promptTokens: Int(sqlite3_column_int(stmt, 4)),
            cachedTokens: Int(sqlite3_column_int(stmt, 5)),
            completionTokens: Int(sqlite3_column_int(stmt, 6)),
            ttftMs: ttft,
            totalMs: sqlite3_column_double(stmt, 8),
            toolCallsCount: Int(sqlite3_column_int(stmt, 9)),
            status: requiredText(stmt, 10),
            error: optionalText(stmt, 11),
            detailJSON: optionalText(stmt, 12),
            createdAt: sqlite3_column_double(stmt, 13)
        )
    }

    // MARK: - Low-Level SQLite Helpers

    private func exec(_ sql: String) throws {
        var errMsg: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, sql, nil, nil, &errMsg)
        if rc != SQLITE_OK {
            let msg = errMsg.map { String(cString: $0) } ?? "code \(rc)"
            if let errMsg { sqlite3_free(errMsg) }
            throw StoreError.sqlFailed(msg)
        }
    }

    private func prepare(_ sql: String) throws -> OpaquePointer {
        var stmt: OpaquePointer?
        let rc = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        guard rc == SQLITE_OK, let stmt else {
            let msg = db.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "code \(rc)"
            throw StoreError.sqlFailed("\(msg) in SQL: \(sql)")
        }
        return stmt
    }

    private func stepDone(_ stmt: OpaquePointer) throws {
        let rc = sqlite3_step(stmt)
        guard rc == SQLITE_DONE else {
            let msg = db.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "code \(rc)"
            throw StoreError.sqlFailed(msg)
        }
    }

    private func bindText(_ stmt: OpaquePointer, _ idx: Int32, _ value: String) {
        sqlite3_bind_text(stmt, idx, value, -1, sqliteTransient)
    }

    private func bindOptionalText(_ stmt: OpaquePointer, _ idx: Int32, _ value: String?) {
        if let value {
            sqlite3_bind_text(stmt, idx, value, -1, sqliteTransient)
        } else {
            sqlite3_bind_null(stmt, idx)
        }
    }

    private func requiredText(_ stmt: OpaquePointer, _ col: Int32) -> String {
        sqlite3_column_text(stmt, col).map { String(cString: $0) } ?? ""
    }

    private func optionalText(_ stmt: OpaquePointer, _ col: Int32) -> String? {
        guard sqlite3_column_type(stmt, col) != SQLITE_NULL,
              let ptr = sqlite3_column_text(stmt, col) else { return nil }
        return String(cString: ptr)
    }
}
