import Foundation
import SQLite3

struct Suggestion: Identifiable, Hashable {
    let id: String
    let version: Double
    let albumID: String
    let distance: Double
    let date: Double
}

struct ScanRecord {
    let item: Suggestion
    let reviewed: Bool
}

/// Opened and used only on the library engine's actor.
final class ReviewIndex {
    private let db: OpaquePointer
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    init(url: URL) throws {
        var connection: OpaquePointer?
        let result = sqlite3_open_v2(url.path, &connection, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil)
        guard result == SQLITE_OK, let connection else {
            if let connection { sqlite3_close(connection) }
            throw IndexError.unavailable
        }
        db = connection
        do {
            try execute("PRAGMA journal_mode=WAL")
            try execute("CREATE TABLE IF NOT EXISTS scope (value TEXT NOT NULL)")
            try execute("CREATE TABLE IF NOT EXISTS reference_model (value TEXT NOT NULL)")
            try execute("""
                CREATE TABLE IF NOT EXISTS entries (
                    id TEXT PRIMARY KEY, version REAL NOT NULL, album TEXT NOT NULL,
                    distance REAL NOT NULL, date REAL NOT NULL, reviewed INTEGER NOT NULL
                )
                """)
            try execute("CREATE INDEX IF NOT EXISTS relevance_queue ON entries(reviewed, album, distance, date DESC, id)")
        } catch {
            throw error
        }
    }

    deinit { sqlite3_close(db) }

    func useScope(_ scope: String) throws {
        let current = try statement("SELECT value FROM scope") { stmt -> String? in
            switch sqlite3_step(stmt) {
            case SQLITE_ROW: return string(stmt, 0)
            case SQLITE_DONE: return nil
            default: throw error()
            }
        }
        guard current != scope else { return }
        try transaction {
            try execute("DELETE FROM entries")
            try execute("DELETE FROM scope")
            try execute("DELETE FROM reference_model")
            try statement("INSERT INTO scope VALUES (?)") { stmt in
                bind(scope, to: stmt, at: 1)
                try finish(stmt)
            }
        }
    }

    func useReferences(_ fingerprint: String) throws {
        let matches = try statement("SELECT 1 FROM reference_model WHERE value = ?") { stmt in
            bind(fingerprint, to: stmt, at: 1)
            return sqlite3_step(stmt) == SQLITE_ROW
        }
        guard !matches else { return }
        try transaction {
            try execute("DELETE FROM entries")
            try execute("DELETE FROM reference_model")
            try statement("INSERT INTO reference_model VALUES (?)") { stmt in
                bind(fingerprint, to: stmt, at: 1)
                try finish(stmt)
            }
        }
    }

    func weakMatchCount() throws -> Int {
        try statement("SELECT COUNT(*) FROM entries WHERE reviewed = 1") { stmt in
            guard sqlite3_step(stmt) == SQLITE_ROW else { throw error() }
            return Int(sqlite3_column_int64(stmt, 0))
        }
    }

    func versions() throws -> [String: Double] {
        try statement("SELECT id, version FROM entries") { stmt in
            var values: [String: Double] = [:]
            try rows(stmt) { values[string(stmt, 0)] = sqlite3_column_double(stmt, 1) }
            return values
        }
    }

    func save(_ batch: [ScanRecord]) throws {
        guard !batch.isEmpty else { return }
        try transaction {
            try statement("INSERT OR REPLACE INTO entries VALUES (?, ?, ?, ?, ?, ?)") { stmt in
                for row in batch {
                    let item = row.item
                    bind(item.id, to: stmt, at: 1)
                    sqlite3_bind_double(stmt, 2, item.version)
                    bind(item.albumID, to: stmt, at: 3)
                    sqlite3_bind_double(stmt, 4, item.distance)
                    sqlite3_bind_double(stmt, 5, item.date)
                    sqlite3_bind_int(stmt, 6, row.reviewed ? 1 : 0)
                    try finish(stmt)
                    sqlite3_reset(stmt)
                }
            }
        }
    }

    func remove(_ ids: Set<String>) throws {
        guard !ids.isEmpty else { return }
        try transaction {
            try statement("DELETE FROM entries WHERE id = ?") { stmt in
                for id in ids {
                    bind(id, to: stmt, at: 1)
                    try finish(stmt)
                    sqlite3_reset(stmt)
                }
            }
        }
    }

    func counts() throws -> [String: Int] {
        try statement("SELECT album, COUNT(*) FROM entries WHERE reviewed = 0 GROUP BY album") { stmt in
            var result: [String: Int] = [:]
            try rows(stmt) { result[string(stmt, 0)] = Int(sqlite3_column_int64(stmt, 1)) }
            return result
        }
    }

    func setSkipped(_ ids: Set<String>, skipped: Bool) throws {
        try transaction {
            try statement("UPDATE entries SET reviewed = ? WHERE id = ? AND reviewed = ?") { stmt in
                for id in ids {
                    sqlite3_bind_int(stmt, 1, skipped ? 2 : 0)
                    bind(id, to: stmt, at: 2)
                    sqlite3_bind_int(stmt, 3, skipped ? 0 : 2)
                    try finish(stmt)
                    sqlite3_reset(stmt)
                }
            }
        }
    }

    func suggestions(in albumID: String, limit: Int? = nil) throws -> [Suggestion] {
        try statement("SELECT id, version, album, distance, date FROM entries WHERE reviewed = 0 AND album = ? ORDER BY distance, date DESC, id LIMIT ?") { stmt in
            bind(albumID, to: stmt, at: 1)
            sqlite3_bind_int64(stmt, 2, limit.map(Int64.init) ?? -1)
            var result: [Suggestion] = []
            try rows(stmt) {
                result.append(Suggestion(id: string(stmt, 0), version: sqlite3_column_double(stmt, 1),
                                         albumID: string(stmt, 2), distance: sqlite3_column_double(stmt, 3),
                                         date: sqlite3_column_double(stmt, 4)))
            }
            return result
        }
    }

    private func transaction(_ body: () throws -> Void) throws {
        try execute("BEGIN IMMEDIATE")
        do { try body(); try execute("COMMIT") }
        catch { try? execute("ROLLBACK"); throw error }
    }

    private func execute(_ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw error() }
    }

    private func statement<T>(_ sql: String, _ body: (OpaquePointer) throws -> T) throws -> T {
        var value: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &value, nil) == SQLITE_OK, let value else { throw error() }
        defer { sqlite3_finalize(value) }
        return try body(value)
    }

    private func bind(_ value: String, to stmt: OpaquePointer, at index: Int32) {
        sqlite3_bind_text(stmt, index, value, -1, Self.transient)
    }

    private func finish(_ stmt: OpaquePointer) throws {
        guard sqlite3_step(stmt) == SQLITE_DONE else { throw error() }
    }

    private func rows(_ stmt: OpaquePointer, _ body: () -> Void) throws {
        var result = sqlite3_step(stmt)
        while result == SQLITE_ROW { body(); result = sqlite3_step(stmt) }
        guard result == SQLITE_DONE else { throw error() }
    }

    private func string(_ stmt: OpaquePointer, _ column: Int32) -> String {
        String(cString: sqlite3_column_text(stmt, column))
    }

    private func error() -> NSError {
        NSError(domain: "PhotoHelper.Index", code: Int(sqlite3_errcode(db)),
                userInfo: [NSLocalizedDescriptionKey: "本机索引读写失败：" + String(cString: sqlite3_errmsg(db))])
    }
    private enum IndexError: LocalizedError {
        case unavailable
        var errorDescription: String? { "无法打开本机索引。" }
    }
}
