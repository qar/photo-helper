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

struct PendingAlbumSummary {
    let count: Int
    let previewID: String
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
            try execute("CREATE TABLE IF NOT EXISTS archive_run (id TEXT PRIMARY KEY, previous_model TEXT)")
            try execute("CREATE TABLE IF NOT EXISTS archive_baseline AS SELECT * FROM entries WHERE 0")
            try execute("CREATE UNIQUE INDEX IF NOT EXISTS archive_baseline_id ON archive_baseline(id)")
            try execute("""
                CREATE TABLE IF NOT EXISTS duplicate_print_v1 (
                    id TEXT PRIMARY KEY, version REAL NOT NULL, hash INTEGER NOT NULL,
                    colors BLOB NOT NULL, digest BLOB
                )
                """)
        } catch {
            throw error
        }
    }

    deinit { sqlite3_close(db) }

    func useScope(_ scope: String, upgradingFrom previousPolicyScopes: [String] = []) throws {
        let current = try statement("SELECT value FROM scope") { stmt -> String? in
            switch sqlite3_step(stmt) {
            case SQLITE_ROW: return string(stmt, 0)
            case SQLITE_DONE: return nil
            default: throw error()
            }
        }
        guard current != scope else { return }
        try transaction {
            let policyUpgrade = current.map(previousPolicyScopes.contains) ?? false
            try clearArchiveRun()
            try execute(policyUpgrade ? "DELETE FROM entries WHERE reviewed != 2" : "DELETE FROM entries")
            try execute("DELETE FROM scope")
            try execute("DELETE FROM reference_model")
            try statement("INSERT INTO scope VALUES (?)") { stmt in
                bind(scope, to: stmt, at: 1)
                try finish(stmt)
            }
        }
    }

    func activeArchiveRun() throws -> String? {
        try statement("SELECT id FROM archive_run") { stmt in
            switch sqlite3_step(stmt) {
            case SQLITE_ROW: return string(stmt, 0)
            case SQLITE_DONE: return nil
            default: throw error()
            }
        }
    }

    func beginArchiveRun() throws -> String {
        try transaction {
            if let current = try activeArchiveRun() { return current }
            let id = UUID().uuidString
            try statement("INSERT INTO archive_run VALUES (?, (SELECT value FROM reference_model))") { stmt in
                bind(id, to: stmt, at: 1)
                try finish(stmt)
            }
            // The reference model can change on resume. Keep the previous decisions with their model.
            try execute("INSERT INTO archive_baseline SELECT * FROM entries")
            return id
        }
    }

    func finishArchiveRun(_ id: String) throws {
        try transaction {
            guard try activeArchiveRun() == id else { return }
            try clearArchiveRun()
        }
    }

    func discardArchiveRun(_ id: String) throws {
        try transaction {
            guard try activeArchiveRun() == id else { return }
            try execute("DELETE FROM entries WHERE reviewed != 2")
            try execute("INSERT OR IGNORE INTO entries SELECT * FROM archive_baseline")
            try execute("DELETE FROM reference_model")
            try execute("INSERT INTO reference_model SELECT previous_model FROM archive_run WHERE previous_model IS NOT NULL")
            try clearArchiveRun()
        }
    }

    func discardPending(expectedCount: Int) throws {
        try transaction {
            guard expectedCount > 0, try activeArchiveRun() == nil else { throw LibraryProblem.changed }
            try execute("DELETE FROM entries WHERE reviewed = 0")
            guard sqlite3_changes(db) == expectedCount else { throw LibraryProblem.changed }
        }
    }

    private func clearArchiveRun() throws {
        try execute("DELETE FROM archive_baseline")
        try execute("DELETE FROM archive_run")
    }

    func useReferences(_ fingerprint: String) throws {
        let matches = try statement("SELECT 1 FROM reference_model WHERE value = ?") { stmt in
            bind(fingerprint, to: stmt, at: 1)
            return sqlite3_step(stmt) == SQLITE_ROW
        }
        guard !matches else { return }
        try transaction {
            try execute("DELETE FROM entries WHERE reviewed != 2")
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
        try readVersions("SELECT id, version FROM entries")
    }

    func baselineOnlyVersions() throws -> [String: Double] {
        try readVersions("""
            SELECT b.id, b.version FROM archive_baseline b
            WHERE NOT EXISTS (SELECT 1 FROM entries e WHERE e.id = b.id)
            """)
    }

    private func readVersions(_ query: String) throws -> [String: Double] {
        try statement(query) { stmt in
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
            try deleteRows("DELETE FROM entries WHERE id = ?", ids: ids)
            try deleteRows("DELETE FROM archive_baseline WHERE id = ?", ids: ids)
        }
    }

    func discardSuggestions(_ items: [Suggestion]) throws {
        guard !items.isEmpty else { return }
        try transaction {
            try statement("DELETE FROM entries WHERE id = ? AND version = ? AND album = ? AND reviewed = 0") { stmt in
                for item in items {
                    bind(item.id, to: stmt, at: 1)
                    sqlite3_bind_double(stmt, 2, item.version)
                    bind(item.albumID, to: stmt, at: 3)
                    try finish(stmt)
                    guard sqlite3_changes(db) == 1 else { throw LibraryProblem.changed }
                    sqlite3_reset(stmt)
                }
            }
            try deleteRows("DELETE FROM archive_baseline WHERE id = ?", ids: Set(items.map(\.id)))
        }
    }

    private func deleteRows(_ query: String, ids: Set<String>) throws {
        try statement(query) { stmt in
            for id in ids {
                bind(id, to: stmt, at: 1)
                try finish(stmt)
                sqlite3_reset(stmt)
            }
        }
    }

    func counts() throws -> [String: Int] {
        try pendingAlbums().mapValues(\.count)
    }

    func pendingAlbums() throws -> [String: PendingAlbumSummary] {
        try statement("""
            SELECT groups.album, groups.total, (
                SELECT id FROM entries WHERE reviewed = 0 AND album = groups.album
                ORDER BY distance, date DESC, id LIMIT 1
            )
            FROM (SELECT album, COUNT(*) AS total FROM entries WHERE reviewed = 0 GROUP BY album) AS groups
            """) { stmt in
            var result: [String: PendingAlbumSummary] = [:]
            try rows(stmt) {
                result[string(stmt, 0)] = PendingAlbumSummary(count: Int(sqlite3_column_int64(stmt, 1)), previewID: string(stmt, 2))
            }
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
            if !skipped {
                // Undoing a skip from before this run must also survive a later discard.
                try statement("""
                    UPDATE archive_baseline SET reviewed = 0 WHERE id = ? AND reviewed = 2
                    AND EXISTS (SELECT 1 FROM entries WHERE id = archive_baseline.id AND reviewed = 0)
                    """) { stmt in
                    for id in ids {
                        bind(id, to: stmt, at: 1)
                        try finish(stmt)
                        sqlite3_reset(stmt)
                    }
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

    func duplicatePrints() throws -> [String: CachedDuplicatePrint] {
        try statement("SELECT id, version, hash, colors, digest FROM duplicate_print_v1") { stmt in
            var result: [String: CachedDuplicatePrint] = [:]
            try rows(stmt) {
                guard let colors = blob(stmt, 3), colors.count == 192 else { return }
                let visual = VisualFingerprint(hash: UInt64(bitPattern: sqlite3_column_int64(stmt, 2)), colors: colors)
                result[string(stmt, 0)] = CachedDuplicatePrint(version: sqlite3_column_double(stmt, 1),
                                                             visual: visual, digest: blob(stmt, 4))
            }
            return result
        }
    }

    func saveDuplicatePrints(_ samples: [DuplicateSample]) throws {
        guard !samples.isEmpty else { return }
        try transaction {
            try statement("INSERT OR REPLACE INTO duplicate_print_v1 (id, version, hash, colors, digest) VALUES (?, ?, ?, ?, ?)") { stmt in
                for sample in samples {
                    bind(sample.photo.id, to: stmt, at: 1)
                    sqlite3_bind_double(stmt, 2, sample.photo.version)
                    sqlite3_bind_int64(stmt, 3, Int64(bitPattern: sample.visual.hash))
                    bind(sample.visual.colors, to: stmt, at: 4)
                    if let digest = sample.digest { bind(digest, to: stmt, at: 5) }
                    else { sqlite3_bind_null(stmt, 5) }
                    try finish(stmt)
                    sqlite3_reset(stmt)
                }
            }
        }
    }

    func pruneDuplicatePrints(_ ids: Set<String>) throws {
        guard !ids.isEmpty else { return }
        try transaction {
            try statement("DELETE FROM duplicate_print_v1 WHERE id = ?") { stmt in
                for id in ids {
                    bind(id, to: stmt, at: 1)
                    try finish(stmt)
                    sqlite3_reset(stmt)
                }
            }
        }
    }

    private func transaction<T>(_ body: () throws -> T) throws -> T {
        try execute("BEGIN IMMEDIATE")
        do {
            let result = try body()
            try execute("COMMIT")
            return result
        }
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

    private func bind(_ value: Data, to stmt: OpaquePointer, at index: Int32) {
        _ = value.withUnsafeBytes { sqlite3_bind_blob(stmt, index, $0.baseAddress, Int32($0.count), Self.transient) }
    }

    private func blob(_ stmt: OpaquePointer, _ column: Int32) -> Data? {
        guard let bytes = sqlite3_column_blob(stmt, column) else { return nil }
        return Data(bytes: bytes, count: Int(sqlite3_column_bytes(stmt, column)))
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
