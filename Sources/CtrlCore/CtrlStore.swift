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

public struct StoredWatchRecord: Codable, Equatable, Sendable {
    public var id: String
    public var kind: String
    public var condition: String
    public var label: String
    public var target: String?
    public var pattern: String?
    public var wakeup: String
    public var onTrigger: String?
    public var createdInUntrustedThread: Bool
    public var createdAt: Double
    /// When a timer goes off, or when a watch gives up. A watch without one waits until it happens.
    public var expiresAt: Double?
    /// What the watch needs in order to carry on after a restart, as JSON.
    public var baseline: String?

    public init(
        id: String,
        kind: String,
        condition: String,
        label: String,
        target: String? = nil,
        pattern: String? = nil,
        wakeup: String,
        onTrigger: String? = nil,
        createdInUntrustedThread: Bool = false,
        createdAt: Double,
        expiresAt: Double?,
        baseline: String? = nil
    ) {
        self.id = id
        self.kind = kind
        self.condition = condition
        self.label = label
        self.target = target
        self.pattern = pattern
        self.wakeup = wakeup
        self.onTrigger = onTrigger
        self.createdInUntrustedThread = createdInUntrustedThread
        self.createdAt = createdAt
        self.expiresAt = expiresAt
        self.baseline = baseline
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
    var db: OpaquePointer?
    let lock = NSLock()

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

    public static let currentSchemaVersion: Int32 = 5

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
            if existingVersion > 0, path != ":memory:" { try backUp(version: existingVersion) }

            try exec("BEGIN IMMEDIATE;")
            do {
                var versionInTx = try readUserVersion()
                if versionInTx < 1 {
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
                        thread_id UNINDEXED,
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
                    """)
                    versionInTx = 1
                }
                if versionInTx < 2 {
                    try migrateV1ToV2()
                    versionInTx = 2
                }
                if versionInTx < 3 {
                    try migrateV2ToV3()
                    versionInTx = 3
                }
                if versionInTx < 4 {
                    try migrateV3ToV4()
                    versionInTx = 4
                }
                if versionInTx < 5 {
                    try migrateV4ToV5()
                    versionInTx = 5
                }
                try exec("PRAGMA user_version = \(Self.currentSchemaVersion);")
                try exec("COMMIT;")
            } catch {
                _ = try? exec("ROLLBACK;")
                throw error
            }
        }
    }

    private func migrateV1ToV2() throws {
        try exec("CREATE INDEX IF NOT EXISTS idx_traces_thread ON traces(thread_id, created_at);")
        if !(try tableHasColumn(table: "threads", column: "summary_source")) {
            try exec("ALTER TABLE threads ADD COLUMN summary_source TEXT;")
        }
        if !(try tableHasColumn(table: "threads", column: "indexed_trace_count")) {
            try exec("ALTER TABLE threads ADD COLUMN indexed_trace_count INTEGER NOT NULL DEFAULT 0;")
        }
        // Preserve any existing v1 history_fts rows while adding unindexed thread_id column.
        if !(try tableHasColumn(table: "history_fts", column: "thread_id")) {
            try exec("""
            CREATE TEMP TABLE _history_fts_v1_backup AS
                SELECT summary, apps, tags, created_at FROM history_fts;
            DROP TABLE history_fts;
            CREATE VIRTUAL TABLE history_fts USING fts5(
                summary,
                apps,
                tags,
                thread_id UNINDEXED,
                created_at UNINDEXED
            );
            INSERT INTO history_fts(summary, apps, tags, thread_id, created_at)
                SELECT summary, apps, tags, '', created_at FROM _history_fts_v1_backup;
            DROP TABLE _history_fts_v1_backup;
            """)
        }
        // Backfill accurate thread updated_at timestamps from traces and turns.
        try exec("""
        UPDATE threads
        SET updated_at = MAX(
            updated_at,
            COALESCE((SELECT MAX(created_at) FROM traces WHERE traces.thread_id = threads.id), updated_at),
            COALESCE((SELECT MAX(created_at) FROM turns WHERE turns.thread_id = threads.id), updated_at)
        );
        """)
    }

    private func migrateV2ToV3() throws {
        try exec("""
        CREATE TABLE IF NOT EXISTS watches (
            id TEXT PRIMARY KEY,
            kind TEXT NOT NULL,
            condition TEXT NOT NULL,
            label TEXT NOT NULL,
            target TEXT,
            pattern TEXT,
            wakeup TEXT NOT NULL,
            on_trigger TEXT,
            created_in_untrusted_thread INTEGER NOT NULL DEFAULT 0,
            created_at REAL NOT NULL,
            expires_at REAL NOT NULL
        );
        """)
    }

    private func migrateV3ToV4() throws {
        try exec("""
        ALTER TABLE watches RENAME TO _watches_v3;
        CREATE TABLE watches (
            id TEXT PRIMARY KEY,
            kind TEXT NOT NULL,
            condition TEXT NOT NULL,
            label TEXT NOT NULL,
            target TEXT,
            pattern TEXT,
            wakeup TEXT NOT NULL,
            on_trigger TEXT,
            created_in_untrusted_thread INTEGER NOT NULL DEFAULT 0,
            created_at REAL NOT NULL,
            expires_at REAL,
            baseline TEXT
        );
        INSERT INTO watches SELECT *, NULL FROM _watches_v3;
        DROP TABLE _watches_v3;
        """)
    }

    private func tableHasColumn(table: String, column: String) throws -> Bool {
        let stmt = try prepare("PRAGMA table_info(\(table));")
        defer { sqlite3_finalize(stmt) }
        while sqlite3_step(stmt) == SQLITE_ROW {
            if requiredText(stmt, 1).caseInsensitiveCompare(column) == .orderedSame {
                return true
            }
        }
        return false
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
        let trimmedBundle = bundleID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveBundleID = (trimmedBundle?.isEmpty == true) ? nil : trimmedBundle
        lock.lock()
        defer { lock.unlock() }
        let stmt = try prepare("INSERT INTO app_rules(bundle_id, rule_text, created_at) VALUES(?, ?, ?)")
        defer { sqlite3_finalize(stmt) }
        bindOptionalText(stmt, 1, effectiveBundleID)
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

    public func ensureThread(id: String) throws {
        lock.lock()
        defer { lock.unlock() }
        try run("""
        INSERT INTO threads(id, created_at, updated_at) VALUES(?1, ?2, ?2)
        ON CONFLICT(id) DO UPDATE SET updated_at = MAX(updated_at, excluded.updated_at)
        """) { row in
            bindText(row, 1, id)
            sqlite3_bind_double(row, 2, Date().timeIntervalSince1970)
        }
    }

    /// Adds a message to the permanent record, and returns its number there.
    @discardableResult
    public func appendTurn(_ turn: StoredTurnRecord) throws -> Int64 {
        lock.lock()
        defer { lock.unlock() }
        var id: Int64 = 0
        try inTransaction {
            try run("""
            INSERT INTO turns(thread_id, role, content, tool_calls_json, tool_call_id, tool_name, created_at)
            VALUES(?, ?, ?, ?, ?, ?, ?)
            """) { row in
                bindText(row, 1, turn.threadID)
                bindText(row, 2, turn.role)
                bindOptionalText(row, 3, turn.content)
                bindOptionalText(row, 4, turn.toolCallsJSON)
                bindOptionalText(row, 5, turn.toolCallID)
                bindOptionalText(row, 6, turn.toolName)
                sqlite3_bind_double(row, 7, turn.createdAt)
            }
            id = sqlite3_last_insert_rowid(db)
            try addToRecall(
                Self.gist(role: turn.role, content: turn.content, callsJSON: turn.toolCallsJSON),
                ref: "m\(id)", who: Self.name(forRole: turn.role), at: turn.createdAt
            )
            try touchThreadUnlocked(id: turn.threadID, timestamp: turn.createdAt)
        }
        return id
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

    private func touchThreadUnlocked(id: String, timestamp: Double) throws {
        let stmt = try prepare("UPDATE threads SET updated_at = MAX(updated_at, ?) WHERE id = ?")
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_double(stmt, 1, timestamp)
        bindText(stmt, 2, id)
        try stepDone(stmt)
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
        try touchThreadUnlocked(id: trace.threadID, timestamp: trace.createdAt)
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

    // MARK: - Persisted Background Watches

    public func upsertWatch(_ record: StoredWatchRecord) throws {
        lock.lock()
        defer { lock.unlock() }
        let stmt = try prepare("""
        INSERT INTO watches (
            id, kind, condition, label, target, pattern, wakeup, on_trigger,
            created_in_untrusted_thread, created_at, expires_at, baseline
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(id) DO UPDATE SET
            kind = excluded.kind,
            condition = excluded.condition,
            label = excluded.label,
            target = excluded.target,
            pattern = excluded.pattern,
            wakeup = excluded.wakeup,
            on_trigger = excluded.on_trigger,
            created_in_untrusted_thread = excluded.created_in_untrusted_thread,
            created_at = excluded.created_at,
            expires_at = excluded.expires_at,
            baseline = excluded.baseline
        """)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, record.id)
        bindText(stmt, 2, record.kind)
        bindText(stmt, 3, record.condition)
        bindText(stmt, 4, record.label)
        bindOptionalText(stmt, 5, record.target)
        bindOptionalText(stmt, 6, record.pattern)
        bindText(stmt, 7, record.wakeup)
        bindOptionalText(stmt, 8, record.onTrigger)
        sqlite3_bind_int(stmt, 9, record.createdInUntrustedThread ? 1 : 0)
        sqlite3_bind_double(stmt, 10, record.createdAt)
        if let expiresAt = record.expiresAt {
            sqlite3_bind_double(stmt, 11, expiresAt)
        } else {
            sqlite3_bind_null(stmt, 11)
        }
        bindOptionalText(stmt, 12, record.baseline)
        try stepDone(stmt)
    }

    public func deleteWatch(id: String) throws {
        lock.lock()
        defer { lock.unlock() }
        let stmt = try prepare("DELETE FROM watches WHERE id = ?")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, id)
        try stepDone(stmt)
    }

    public func listWatches() throws -> [StoredWatchRecord] {
        lock.lock()
        defer { lock.unlock() }
        let stmt = try prepare("""
        SELECT id, kind, condition, label, target, pattern, wakeup, on_trigger,
               created_in_untrusted_thread, created_at, expires_at, baseline
        FROM watches ORDER BY created_at ASC
        """)
        defer { sqlite3_finalize(stmt) }
        var out: [StoredWatchRecord] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append(StoredWatchRecord(
                id: requiredText(stmt, 0),
                kind: requiredText(stmt, 1),
                condition: requiredText(stmt, 2),
                label: requiredText(stmt, 3),
                target: optionalText(stmt, 4),
                pattern: optionalText(stmt, 5),
                wakeup: requiredText(stmt, 6),
                onTrigger: optionalText(stmt, 7),
                createdInUntrustedThread: sqlite3_column_int(stmt, 8) != 0,
                createdAt: sqlite3_column_double(stmt, 9),
                expiresAt: sqlite3_column_type(stmt, 10) == SQLITE_NULL ? nil : sqlite3_column_double(stmt, 10),
                baseline: optionalText(stmt, 11)
            ))
        }
        return out
    }

    public func clearAllWatches() throws {
        lock.lock()
        defer { lock.unlock() }
        try exec("DELETE FROM watches;")
    }

    // MARK: - Low-Level SQLite Helpers

    func exec(_ sql: String) throws {
        var errMsg: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, sql, nil, nil, &errMsg)
        if rc != SQLITE_OK {
            let msg = errMsg.map { String(cString: $0) } ?? "code \(rc)"
            if let errMsg { sqlite3_free(errMsg) }
            throw StoreError.sqlFailed(msg)
        }
    }

    func prepare(_ sql: String) throws -> OpaquePointer {
        var stmt: OpaquePointer?
        let rc = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        guard rc == SQLITE_OK, let stmt else {
            let msg = db.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "code \(rc)"
            throw StoreError.sqlFailed("\(msg) in SQL: \(sql)")
        }
        return stmt
    }

    func stepDone(_ stmt: OpaquePointer) throws {
        let rc = sqlite3_step(stmt)
        guard rc == SQLITE_DONE else {
            let msg = db.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "code \(rc)"
            throw StoreError.sqlFailed(msg)
        }
    }

    func bindText(_ stmt: OpaquePointer, _ idx: Int32, _ value: String) {
        sqlite3_bind_text(stmt, idx, value, -1, sqliteTransient)
    }

    func bindOptionalText(_ stmt: OpaquePointer, _ idx: Int32, _ value: String?) {
        if let value {
            sqlite3_bind_text(stmt, idx, value, -1, sqliteTransient)
        } else {
            sqlite3_bind_null(stmt, idx)
        }
    }

    func requiredText(_ stmt: OpaquePointer, _ col: Int32) -> String {
        sqlite3_column_text(stmt, col).map { String(cString: $0) } ?? ""
    }

    func optionalText(_ stmt: OpaquePointer, _ col: Int32) -> String? {
        guard sqlite3_column_type(stmt, col) != SQLITE_NULL,
              let ptr = sqlite3_column_text(stmt, col) else { return nil }
        return String(cString: ptr)
    }
}
