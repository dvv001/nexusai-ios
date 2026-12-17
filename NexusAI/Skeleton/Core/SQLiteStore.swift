// SQLiteStore — user v2 engine (2026-12-18 merge), adapted to the
// real engine models. WAL + foreign keys + indexed tables +
// incremental UPSERT (v2), with payload_json columns carrying the
// full EngineSession/EngineMessage JSON so no field is lost
// (toolCalls, attachments, reaction, quote, thoughtSignature).
// EngineStore migrates store.json sessions/messages in on first
// save; store.json remains the fallback/backup and settings store,
// so a SQLite failure can never lose data. sqlite3 is already
// linked for fakefs (project.yml OTHER_LDFLAGS -lsqlite3).

import Foundation
import SQLite3

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

enum SQLiteStoreError: LocalizedError, Sendable {
    case openFailed(String)
    case prepareFailed(String)
    case stepFailed(String)

    var errorDescription: String? {
        switch self {
        case .openFailed(let m): return "数据库打开失败：\(m)"
        case .prepareFailed(let m): return "SQL 编译失败：\(m)"
        case .stepFailed(let m): return "SQL 执行失败：\(m)"
        }
    }
}

actor SQLiteStore {
    static let shared = SQLiteStore()

    private var db: OpaquePointer?
    private let dbURL: URL
    private let currentSchemaVersion: Int32 = 2
    private let jsonEncoder = JSONEncoder()
    private let jsonDecoder = JSONDecoder()

    init(filename: String = "nexusai_v2.sqlite3") {
        let base = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let folder = base.appendingPathComponent("NexusAI", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: true)
        self.dbURL = folder.appendingPathComponent(filename)
        jsonEncoder.dateEncodingStrategy = .iso8601
        jsonDecoder.dateDecodingStrategy = .iso8601
    }

    deinit {
        if let db { sqlite3_close(db) }
    }

    // MARK: - Open & migrate (v2)

    func openIfNeeded() throws {
        if db != nil { return }
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(dbURL.path, &handle, flags, nil) == SQLITE_OK,
              let handle else {
            let msg = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "unknown"
            sqlite3_close(handle)
            throw SQLiteStoreError.openFailed(msg)
        }
        self.db = handle
        try execute("PRAGMA journal_mode = WAL;")
        try execute("PRAGMA synchronous = NORMAL;")
        try execute("PRAGMA foreign_keys = ON;")
        try migrateIfNeeded()
    }

    private func migrateIfNeeded() throws {
        let version = try queryUserVersion()
        if version >= currentSchemaVersion { return }
        try execute("""
        CREATE TABLE IF NOT EXISTS sessions (
            id TEXT PRIMARY KEY,
            title TEXT NOT NULL,
            preview TEXT NOT NULL DEFAULT '',
            created_at REAL NOT NULL,
            updated_at REAL NOT NULL,
            payload_json TEXT NOT NULL DEFAULT '{}'
        );
        CREATE INDEX IF NOT EXISTS idx_sessions_updated ON sessions(updated_at DESC);

        CREATE TABLE IF NOT EXISTS messages (
            id TEXT PRIMARY KEY,
            session_id TEXT NOT NULL,
            role TEXT NOT NULL,
            content TEXT NOT NULL,
            tool_records_json TEXT NOT NULL DEFAULT '[]',
            error_text TEXT,
            created_at REAL NOT NULL,
            payload_json TEXT NOT NULL DEFAULT '{}',
            FOREIGN KEY(session_id) REFERENCES sessions(id) ON DELETE CASCADE
        );
        CREATE INDEX IF NOT EXISTS idx_messages_session_created ON messages(session_id, created_at ASC);

        CREATE TABLE IF NOT EXISTS attachments (
            id TEXT PRIMARY KEY,
            session_id TEXT,
            message_id TEXT,
            sha256 TEXT NOT NULL,
            filename TEXT NOT NULL,
            mime_type TEXT NOT NULL,
            byte_size INTEGER NOT NULL,
            relative_path TEXT NOT NULL,
            thumbnail_relative_path TEXT,
            width INTEGER,
            height INTEGER,
            created_at REAL NOT NULL
        );
        CREATE INDEX IF NOT EXISTS idx_attachments_sha ON attachments(sha256);
        CREATE INDEX IF NOT EXISTS idx_attachments_message ON attachments(message_id);

        CREATE TABLE IF NOT EXISTS kv_settings (
            key TEXT PRIMARY KEY,
            value TEXT NOT NULL,
            updated_at REAL NOT NULL
        );
        """)
        try execute("PRAGMA user_version = \(currentSchemaVersion);")
    }

    // MARK: - Engine sessions/messages (incremental UPSERT)

    /// Upsert one session and all its messages in one transaction.
    /// Messages removed from the session are deleted, so the DB
    /// mirrors the live session exactly.
    func upsertEngineSession(_ session: EngineSession) throws {
        try openIfNeeded()
        try execute("BEGIN IMMEDIATE TRANSACTION;")
        do {
            let preview = session.messages.last(where: {
                !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            })?.text.replacingOccurrences(of: "\n", with: " ") ?? ""
            var meta = session
            meta.messages = []
            let payload = (try? String(
                data: jsonEncoder.encode(meta), encoding: .utf8)) ?? "{}"
            try withStatement("""
            INSERT INTO sessions (id, title, preview, created_at, updated_at, payload_json)
            VALUES (?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                title = excluded.title, preview = excluded.preview,
                updated_at = excluded.updated_at,
                payload_json = excluded.payload_json;
            """) { stmt in
                bindText(stmt, 1, session.id)
                bindText(stmt, 2, session.title)
                bindText(stmt, 3, String(preview.prefix(120)))
                sqlite3_bind_double(stmt, 4, session.createdAt / 1000)
                sqlite3_bind_double(stmt, 5, session.updatedAt / 1000)
                bindText(stmt, 6, payload)
                try stepDone(stmt)
            }
            try withStatement("DELETE FROM messages WHERE session_id = ?;") { stmt in
                bindText(stmt, 1, session.id)
                try stepDone(stmt)
            }
            for message in session.messages {
                try upsertEngineMessage(message, sessionID: session.id)
            }
            try execute("COMMIT;")
        } catch {
            try? execute("ROLLBACK;")
            throw error
        }
    }

    private func upsertEngineMessage(_ message: EngineMessage,
                                     sessionID: String) throws {
        let payload = (try? String(
            data: jsonEncoder.encode(message), encoding: .utf8)) ?? "{}"
        let toolJSON = (try? String(
            data: jsonEncoder.encode(message.toolCalls), encoding: .utf8)) ?? "[]"
        try withStatement("""
        INSERT INTO messages (id, session_id, role, content, tool_records_json,
                              error_text, created_at, payload_json)
        VALUES (?, ?, ?, ?, ?, NULL, ?, ?)
        ON CONFLICT(id) DO UPDATE SET
            session_id = excluded.session_id, role = excluded.role,
            content = excluded.content,
            tool_records_json = excluded.tool_records_json,
            created_at = excluded.created_at,
            payload_json = excluded.payload_json;
        """) { stmt in
            bindText(stmt, 1, message.id)
            bindText(stmt, 2, sessionID)
            bindText(stmt, 3, message.role)
            bindText(stmt, 4, message.text)
            bindText(stmt, 5, toolJSON)
            sqlite3_bind_double(stmt, 6, message.createdAt / 1000)
            bindText(stmt, 7, payload)
            try stepDone(stmt)
        }
    }

    /// All sessions with messages, newest first. Throws on any DB
    /// problem so the caller can fall back to store.json.
    func fetchEngineSessions(limit: Int = 500) throws -> [EngineSession] {
        try openIfNeeded()
        var sessions: [EngineSession] = []
        try withStatement("""
        SELECT payload_json FROM sessions ORDER BY updated_at DESC LIMIT ?;
        """) { stmt in
            sqlite3_bind_int(stmt, 1, Int32(limit))
            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let json = columnText(stmt, 0),
                      let session = try? jsonDecoder.decode(
                        EngineSession.self, from: Data(json.utf8))
                else { continue }
                sessions.append(session)
            }
        }
        for i in sessions.indices {
            var messages: [EngineMessage] = []
            try withStatement("""
            SELECT payload_json FROM messages
            WHERE session_id = ? ORDER BY created_at ASC, rowid ASC;
            """) { stmt in
                bindText(stmt, 1, sessions[i].id)
                while sqlite3_step(stmt) == SQLITE_ROW {
                    guard let json = columnText(stmt, 0),
                          let message = try? jsonDecoder.decode(
                            EngineMessage.self, from: Data(json.utf8))
                    else { continue }
                    messages.append(message)
                }
            }
            sessions[i].messages = messages
        }
        return sessions
    }

    func engineSessionCount() throws -> Int {
        try openIfNeeded()
        var count = 0
        try withStatement("SELECT COUNT(*) FROM sessions;") { stmt in
            if sqlite3_step(stmt) == SQLITE_ROW {
                count = Int(sqlite3_column_int(stmt, 0))
            }
        }
        return count
    }

    func deleteEngineSession(id: String) throws {
        try openIfNeeded()
        try withStatement("DELETE FROM sessions WHERE id = ?;") { stmt in
            bindText(stmt, 1, id)
            try stepDone(stmt)
        }
    }

    /// Replace the whole session set (migration / import / save
    /// mirror). One transaction; failure rolls back untouched.
    func replaceAllEngineSessions(_ sessions: [EngineSession]) throws {
        try openIfNeeded()
        try execute("BEGIN IMMEDIATE TRANSACTION;")
        do {
            try execute("DELETE FROM messages;")
            try execute("DELETE FROM sessions;")
            for session in sessions {
                // Inline (no nested transaction): reuse row writers
                // via a savepoint-free path.
                try upsertEngineSessionRows(session)
            }
            try execute("COMMIT;")
        } catch {
            try? execute("ROLLBACK;")
            throw error
        }
    }

    private func upsertEngineSessionRows(_ session: EngineSession) throws {
        let preview = session.messages.last(where: {
            !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        })?.text.replacingOccurrences(of: "\n", with: " ") ?? ""
        var meta = session
        meta.messages = []
        let payload = (try? String(
            data: jsonEncoder.encode(meta), encoding: .utf8)) ?? "{}"
        try withStatement("""
        INSERT INTO sessions (id, title, preview, created_at, updated_at, payload_json)
        VALUES (?, ?, ?, ?, ?, ?)
        ON CONFLICT(id) DO UPDATE SET
            title = excluded.title, preview = excluded.preview,
            updated_at = excluded.updated_at,
            payload_json = excluded.payload_json;
        """) { stmt in
            bindText(stmt, 1, session.id)
            bindText(stmt, 2, session.title)
            bindText(stmt, 3, String(preview.prefix(120)))
            sqlite3_bind_double(stmt, 4, session.createdAt / 1000)
            sqlite3_bind_double(stmt, 5, session.updatedAt / 1000)
            bindText(stmt, 6, payload)
            try stepDone(stmt)
        }
        for message in session.messages {
            try upsertEngineMessage(message, sessionID: session.id)
        }
    }

    /// Incremental sync from the live session set: upsert every
    /// session, delete rows whose session is gone. One transaction.
    func syncEngineSessions(_ sessions: [EngineSession]) throws {
        try openIfNeeded()
        try execute("BEGIN IMMEDIATE TRANSACTION;")
        do {
            var existing = Set<String>()
            try withStatement("SELECT id FROM sessions;") { stmt in
                while sqlite3_step(stmt) == SQLITE_ROW {
                    if let id = columnText(stmt, 0) { existing.insert(id) }
                }
            }
            let keep = Set(sessions.map { $0.id })
            for stale in existing.subtracting(keep) {
                try withStatement("DELETE FROM sessions WHERE id = ?;") { stmt in
                    bindText(stmt, 1, stale)
                    try stepDone(stmt)
                }
            }
            for session in sessions {
                try withStatement(
                    "DELETE FROM messages WHERE session_id = ?;") { stmt in
                    bindText(stmt, 1, session.id)
                    try stepDone(stmt)
                }
                try upsertEngineSessionRows(session)
            }
            try execute("COMMIT;")
        } catch {
            try? execute("ROLLBACK;")
            throw error
        }
    }

    func databaseFileSizeBytes() -> Int64 {
        let attrs = try? FileManager.default.attributesOfItem(atPath: dbURL.path)
        return (attrs?[.size] as? Int64) ?? 0
    }

    // MARK: - Attachments Metadata

    func upsertAttachment(_ att: AttachmentRecord) throws {
        try openIfNeeded()
        let sql = """
        INSERT INTO attachments (
            id, session_id, message_id, sha256, filename, mime_type,
            byte_size, relative_path, thumbnail_relative_path, width, height, created_at
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(id) DO UPDATE SET
            session_id = excluded.session_id,
            message_id = excluded.message_id;
        """
        try withStatement(sql) { stmt in
            bindText(stmt, 1, att.id.uuidString)
            bindOptionalText(stmt, 2, att.sessionID?.uuidString)
            bindOptionalText(stmt, 3, att.messageID?.uuidString)
            bindText(stmt, 4, att.sha256)
            bindText(stmt, 5, att.filename)
            bindText(stmt, 6, att.mimeType)
            sqlite3_bind_int64(stmt, 7, att.byteSize)
            bindText(stmt, 8, att.relativePath)
            bindOptionalText(stmt, 9, att.thumbnailRelativePath)
            if let w = att.width { sqlite3_bind_int(stmt, 10, Int32(w)) } else { sqlite3_bind_null(stmt, 10) }
            if let h = att.height { sqlite3_bind_int(stmt, 11, Int32(h)) } else { sqlite3_bind_null(stmt, 11) }
            sqlite3_bind_double(stmt, 12, att.createdAt.timeIntervalSince1970)
            try stepDone(stmt)
        }
    }

    func findAttachmentBySHA256(_ sha256: String) throws -> AttachmentRecord? {
        try openIfNeeded()
        let sql = """
        SELECT id, session_id, message_id, sha256, filename, mime_type,
               byte_size, relative_path, thumbnail_relative_path, width, height, created_at
        FROM attachments WHERE sha256 = ? LIMIT 1;
        """
        var found: AttachmentRecord?
        try withStatement(sql) { stmt in
            bindText(stmt, 1, sha256)
            if sqlite3_step(stmt) == SQLITE_ROW {
                found = decodeAttachment(stmt)
            }
        }
        return found
    }

    func fetchAttachments(messageID: UUID) throws -> [AttachmentRecord] {
        try openIfNeeded()
        let sql = """
        SELECT id, session_id, message_id, sha256, filename, mime_type,
               byte_size, relative_path, thumbnail_relative_path, width, height, created_at
        FROM attachments WHERE message_id = ? ORDER BY created_at ASC;
        """
        var items: [AttachmentRecord] = []
        try withStatement(sql) { stmt in
            bindText(stmt, 1, messageID.uuidString)
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let att = decodeAttachment(stmt) { items.append(att) }
            }
        }
        return items
    }

    func allReferencedAttachmentPaths() throws -> Set<String> {
        try openIfNeeded()
        var paths = Set<String>()
        try withStatement("SELECT relative_path, thumbnail_relative_path FROM attachments;") { stmt in
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let p = columnText(stmt, 0) { paths.insert(p) }
                if let t = columnText(stmt, 1) { paths.insert(t) }
            }
        }
        return paths
    }

    private func decodeAttachment(_ stmt: OpaquePointer) -> AttachmentRecord? {
        guard let idStr = columnText(stmt, 0), let id = UUID(uuidString: idStr) else { return nil }
        let sID = columnText(stmt, 1).flatMap(UUID.init(uuidString:))
        let mID = columnText(stmt, 2).flatMap(UUID.init(uuidString:))
        let sha = columnText(stmt, 3) ?? ""
        let filename = columnText(stmt, 4) ?? "file"
        let mime = columnText(stmt, 5) ?? "application/octet-stream"
        let size = sqlite3_column_int64(stmt, 6)
        let rel = columnText(stmt, 7) ?? ""
        let thumb = columnText(stmt, 8)
        let w = sqlite3_column_type(stmt, 9) == SQLITE_NULL ? nil : Int(sqlite3_column_int(stmt, 9))
        let h = sqlite3_column_type(stmt, 10) == SQLITE_NULL ? nil : Int(sqlite3_column_int(stmt, 10))
        let created = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 11))
        return AttachmentRecord(
            id: id, sessionID: sID, messageID: mID, sha256: sha, filename: filename,
            mimeType: mime, byteSize: size, relativePath: rel, thumbnailRelativePath: thumb,
            width: w, height: h, createdAt: created
        )
    }


    // MARK: - Key-Value Settings

    func setSetting<T: Encodable>(_ key: String, value: T) throws {
        try openIfNeeded()
        let encoded = try jsonEncoder.encode(value)
        guard let str = String(data: encoded, encoding: .utf8) else { return }
        let sql = """
        INSERT INTO kv_settings (key, value, updated_at)
        VALUES (?, ?, ?)
        ON CONFLICT(key) DO UPDATE SET value = excluded.value, updated_at = excluded.updated_at;
        """
        try withStatement(sql) { stmt in
            bindText(stmt, 1, key)
            bindText(stmt, 2, str)
            sqlite3_bind_double(stmt, 3, Date.now.timeIntervalSince1970)
            try stepDone(stmt)
        }
    }

    func getSetting<T: Decodable>(_ key: String, as type: T.Type) throws -> T? {
        try openIfNeeded()
        var result: String?
        try withStatement("SELECT value FROM kv_settings WHERE key = ? LIMIT 1;") { stmt in
            bindText(stmt, 1, key)
            if sqlite3_step(stmt) == SQLITE_ROW {
                result = columnText(stmt, 0)
            }
        }
        guard let str = result, let data = str.data(using: .utf8) else { return nil }
        return try jsonDecoder.decode(T.self, from: data)
    }


    // MARK: - Low-level SQLite Helpers

    private func execute(_ sql: String) throws {
        guard let db else { return }
        var errMsg: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(db, sql, nil, nil, &errMsg) != SQLITE_OK {
            let msg = errMsg.map { String(cString: $0) } ?? String(cString: sqlite3_errmsg(db))
            sqlite3_free(errMsg)
            throw SQLiteStoreError.stepFailed(msg)
        }
    }

    private func withStatement(_ sql: String, body: (OpaquePointer) throws -> Void) throws {
        guard let db else { throw SQLiteStoreError.openFailed("数据库尚未打开") }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw SQLiteStoreError.prepareFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        try body(stmt)
    }

    private func stepDone(_ stmt: OpaquePointer) throws {
        let rc = sqlite3_step(stmt)
        if rc != SQLITE_DONE && rc != SQLITE_ROW {
            let msg = db.map { String(cString: sqlite3_errmsg($0)) } ?? "rc=\(rc)"
            throw SQLiteStoreError.stepFailed(msg)
        }
    }

    private func queryUserVersion() throws -> Int32 {
        var ver: Int32 = 0
        try withStatement("PRAGMA user_version;") { stmt in
            if sqlite3_step(stmt) == SQLITE_ROW {
                ver = sqlite3_column_int(stmt, 0)
            }
        }
        return ver
    }

    private func bindText(_ stmt: OpaquePointer, _ index: Int32, _ text: String) {
        sqlite3_bind_text(stmt, index, text, -1, SQLITE_TRANSIENT)
    }

    private func bindOptionalText(_ stmt: OpaquePointer, _ index: Int32, _ text: String?) {
        if let text {
            bindText(stmt, index, text)
        } else {
            sqlite3_bind_null(stmt, index)
        }
    }

    private func columnText(_ stmt: OpaquePointer, _ index: Int32) -> String? {
        guard let ptr = sqlite3_column_text(stmt, index) else { return nil }
        return String(cString: ptr)
    }
}
