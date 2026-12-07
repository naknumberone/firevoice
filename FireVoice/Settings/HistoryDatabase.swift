import Foundation
import SQLite3

final class HistoryDatabase: LocalDatabase {
    private struct RetryDetails: Codable {
        let languages: [String]
        let terms: [String]
        let message: String
    }

    private let columns = "id, date, duration, provider, retry, transcript"

    init(directory: URL) throws {
        try super.init(url: directory.appending(path: "history.sqlite"))
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o700], ofItemAtPath: directory.path)
        try execute(
            """
            PRAGMA secure_delete = ON;
            PRAGMA synchronous = FULL;
            PRAGMA fullfsync = ON;
            CREATE TABLE IF NOT EXISTS dictations (
                id TEXT PRIMARY KEY, date REAL NOT NULL, duration REAL NOT NULL,
                provider TEXT NOT NULL, retry TEXT, transcript TEXT,
                CHECK ((retry IS NULL) != (transcript IS NULL))
            );
            CREATE INDEX IF NOT EXISTS dictations_by_date ON dictations(date DESC, id DESC);
            """)
    }

    func transaction(_ work: () throws -> Void) throws {
        try execute("BEGIN IMMEDIATE")
        do {
            try work()
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    func write(_ entry: HistoryEntry, inserting: Bool) throws {
        let sql =
            inserting
            ? "INSERT INTO dictations (\(columns)) VALUES (?1, ?2, ?3, ?4, ?5, ?6)"
            : "UPDATE dictations SET retry = ?5, transcript = ?6 WHERE id = ?1"
        try withStatement(sql) { statement in
            try bind(entry.id.uuidString, to: statement, at: 1)
            if inserting {
                guard
                    sqlite3_bind_double(statement, 2, entry.date.timeIntervalSinceReferenceDate)
                        == SQLITE_OK,
                    sqlite3_bind_double(statement, 3, entry.duration) == SQLITE_OK
                else { throw failure }
                try bind(entry.providerID, to: statement, at: 4)
            }
            var retry: String?
            if entry.transcript == nil {
                let details = RetryDetails(
                    languages: entry.languages, terms: entry.terms, message: entry.message)
                guard let json = String(bytes: try JSONEncoder().encode(details), encoding: .utf8)
                else {
                    throw StorageFailure(code: SQLITE_MISMATCH)
                }
                retry = json
            }
            try bind(retry, to: statement, at: 5)
            try bind(entry.transcript, to: statement, at: 6)
            guard sqlite3_step(statement) == SQLITE_DONE, sqlite3_changes(connection) == 1 else {
                throw failure
            }
        }
    }

    func read(id: UUID) throws -> HistoryEntry? {
        try withStatement("SELECT \(columns) FROM dictations WHERE id = ?") { statement in
            try bind(id.uuidString, to: statement, at: 1)
            switch sqlite3_step(statement) {
            case SQLITE_ROW: return try entry(from: statement)
            case SQLITE_DONE: return nil
            default: throw failure
            }
        }
    }

    func read(before boundary: HistoryEntry?, limit: Int) throws -> [HistoryEntry] {
        let predicate = boundary == nil ? "" : "WHERE (date, id) < (?2, ?3)"
        let sql =
            "SELECT \(columns) FROM dictations \(predicate) ORDER BY date DESC, id DESC LIMIT ?1"
        return try withStatement(sql) { statement in
            guard sqlite3_bind_int64(statement, 1, Int64(limit)) == SQLITE_OK else { throw failure }
            if let boundary {
                guard
                    sqlite3_bind_double(statement, 2, boundary.date.timeIntervalSinceReferenceDate)
                        == SQLITE_OK
                else { throw failure }
                try bind(boundary.id.uuidString, to: statement, at: 3)
            }
            var rows: [HistoryEntry] = []
            var status = sqlite3_step(statement)
            while status == SQLITE_ROW {
                rows.append(try entry(from: statement))
                status = sqlite3_step(statement)
            }
            guard status == SQLITE_DONE else { throw failure }
            return rows
        }
    }

    func delete(id: UUID) throws {
        try withStatement("DELETE FROM dictations WHERE id = ?") { statement in
            try bind(id.uuidString, to: statement, at: 1)
            guard sqlite3_step(statement) == SQLITE_DONE else { throw failure }
        }
    }

    private func entry(from statement: OpaquePointer) throws -> HistoryEntry {
        guard let id = try UUID(uuidString: text(in: statement, at: 0)) else {
            throw StorageFailure(code: SQLITE_CORRUPT)
        }
        var retry: RetryDetails?
        var transcript: String?
        if sqlite3_column_type(statement, 4) != SQLITE_NULL {
            let json = try text(in: statement, at: 4)
            retry = try JSONDecoder().decode(RetryDetails.self, from: Data(json.utf8))
        } else {
            let text = try text(in: statement, at: 5)
            if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { transcript = text }
        }
        return HistoryEntry(
            id: id, date: Date(timeIntervalSinceReferenceDate: sqlite3_column_double(statement, 1)),
            duration: sqlite3_column_double(statement, 2),
            providerID: try text(in: statement, at: 3),
            languages: retry?.languages ?? [], terms: retry?.terms ?? [],
            message: retry?.message ?? "",
            transcript: transcript)
    }
}
