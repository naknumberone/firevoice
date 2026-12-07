import Combine
import Foundation
import SQLite3
import Security

struct ErrorEntry: Equatable, Identifiable {
    let id: Int64
    let timestamp: Date
    let source: String
    let message: String
    let session: UUID?
    let environment: String?

    static let currentEnvironment: String = {
        let version =
            Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        return "Fire Voice " + (version ?? "?") + " (" + (build ?? "?") + ")\nmacOS "
            + ProcessInfo.processInfo.operatingSystemVersionString
    }()

    var supportDetails: String {
        var lines = [timestamp.ISO8601Format() + " · " + source, message]
        if let environment { lines.append(environment) }
        if let session { lines.append("Session: " + session.uuidString) }
        return lines.joined(separator: "\n")
    }
}

@MainActor
final class ErrorHistory: ObservableObject {
    @Published private var pending: [ErrorEntry] = []
    @Published private var page: [ErrorEntry] = []
    @Published private(set) var hasOlder = false
    @Published private(set) var storageUnavailable = false
    private let trace: DictationTrace
    private let databaseURL: URL?
    private let pageSize: Int
    private var database: ErrorDatabase?
    private var pageBoundaries: [Int64] = []

    var entries: [ErrorEntry] { pending.isEmpty ? page : pending.reversed() + page }
    var hasNewer: Bool { !pageBoundaries.isEmpty }

    init(databaseURL: URL? = nil, pageSize: Int = 50, trace: DictationTrace = .errors) {
        self.trace = trace
        self.databaseURL = databaseURL
        self.pageSize = pageSize
        retry()
    }

    static func production() -> ErrorHistory {
        ErrorHistory(
            databaseURL: URL.applicationSupportDirectory.appending(path: "FireVoice/errors.sqlite"))
    }

    func record(source: StaticString, error: Error, session: UUID? = nil) {
        let scoped = error as? SourcedFailure
        let failure = diagnosticFailure(for: scoped?.cause ?? error)
        append(
            source: scoped?.source ?? source, message: failure.message,
            diagnostic: failure.diagnostic,
            session: session)
    }

    func record(source: StaticString, message: DiagnosticMessage, session: UUID? = nil) {
        append(source: source, message: message.text, diagnostic: message, session: session)
    }

    private func append(
        source: StaticString, message: String, diagnostic: DiagnosticMessage, session: UUID?
    ) {
        trace.forSession(session).record("\(source): \(diagnostic)", level: .error)
        pending.append(
            ErrorEntry(
                id: -Int64(pending.count + 1), timestamp: .now, source: source.description,
                message: message, session: session, environment: ErrorEntry.currentEnvironment))
        retry()
    }

    func retry() { load(boundaries: pageBoundaries) }

    func loadOlder() {
        guard hasOlder, let lastID = page.last?.id else { return }
        load(boundaries: pageBoundaries + [lastID])
    }

    func loadNewer() {
        guard hasNewer else { return }
        load(boundaries: Array(pageBoundaries.dropLast()))
    }

    private func load(boundaries: [Int64]) {
        do {
            let database = try database ?? ErrorDatabase(url: databaseURL)
            self.database = database
            if !pending.isEmpty {
                try database.append(pending)
                pending.removeAll()
            }
            let rows = try database.read(before: boundaries.last, limit: pageSize + 1)
            pageBoundaries = boundaries
            page = Array(rows.prefix(pageSize))
            hasOlder = rows.count > pageSize
            if storageUnavailable { trace.record("history.storageRecovered", level: .default) }
            storageUnavailable = false
        } catch {
            if databaseURL != nil { database = nil }
            if !storageUnavailable {
                if let failure = error as? ErrorDatabase.StorageFailure {
                    trace.record("history.storageUnavailable SQLite=\(failure.code)", level: .error)
                } else {
                    trace.record(
                        "history.storageUnavailable code=\((error as NSError).code)", level: .error)
                }
            }
            storageUnavailable = true
        }
    }
}

private final class ErrorDatabase {
    struct StorageFailure: Error { let code: Int32 }
    private var failure: StorageFailure {
        StorageFailure(code: sqlite3_extended_errcode(connection))
    }
    private let connection: OpaquePointer

    init(url: URL?) throws {
        if let url {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
        }
        var handle: OpaquePointer?
        let result = sqlite3_open(url?.path ?? ":memory:", &handle)
        guard result == SQLITE_OK, let handle else {
            sqlite3_close(handle)
            throw StorageFailure(code: result)
        }
        connection = handle
        if let url {
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
        try prepareSchema()
    }

    private func prepareSchema() throws {
        let version = try withStatement("PRAGMA user_version") { statement in
            guard sqlite3_step(statement) == SQLITE_ROW else { throw failure }
            return sqlite3_column_int(statement, 0)
        }
        guard version == 0 else { return }
        try execute("BEGIN IMMEDIATE")
        do {
            try execute(
                """
                CREATE TABLE IF NOT EXISTS errors (
                    id INTEGER PRIMARY KEY, timestamp REAL NOT NULL, source TEXT NOT NULL, message TEXT NOT NULL,
                    session TEXT, environment TEXT
                )
                """)
            let columns = try withStatement("PRAGMA table_info(errors)") { statement in
                var names = Set<String>()
                var status = sqlite3_step(statement)
                while status == SQLITE_ROW {
                    names.insert(try text(in: statement, at: 1))
                    status = sqlite3_step(statement)
                }
                guard status == SQLITE_DONE else { throw failure }
                return names
            }
            if !columns.contains("session") {
                try execute("ALTER TABLE errors ADD COLUMN session TEXT")
            }
            if !columns.contains("environment") {
                try execute("ALTER TABLE errors ADD COLUMN environment TEXT")
            }
            try execute("PRAGMA user_version = 1")
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    deinit { sqlite3_close(connection) }

    func append(_ entries: [ErrorEntry]) throws {
        try execute("BEGIN TRANSACTION")
        do {
            let insert =
                "INSERT INTO errors (timestamp, source, message, session, environment) VALUES (?, ?, ?, ?, ?)"
            try withStatement(insert) { statement in
                for entry in entries {
                    try bind(entry.source, to: statement, at: 2)
                    try bind(entry.message, to: statement, at: 3)
                    try bind(entry.session?.uuidString, to: statement, at: 4)
                    try bind(entry.environment, to: statement, at: 5)
                    guard
                        sqlite3_bind_double(
                            statement, 1, entry.timestamp.timeIntervalSinceReferenceDate)
                            == SQLITE_OK,
                        sqlite3_step(statement) == SQLITE_DONE,
                        sqlite3_reset(statement) == SQLITE_OK
                    else { throw failure }
                }
            }
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    func read(before boundary: Int64?, limit: Int) throws -> [ErrorEntry] {
        let query = """
            SELECT id, timestamp, source, message, session, environment FROM errors
            WHERE id < ? ORDER BY id DESC LIMIT ?
            """
        return try withStatement(query) { statement in
            guard sqlite3_bind_int64(statement, 1, boundary ?? Int64.max) == SQLITE_OK,
                sqlite3_bind_int64(statement, 2, Int64(limit)) == SQLITE_OK
            else { throw failure }
            var rows: [ErrorEntry] = []
            var status = sqlite3_step(statement)
            while status == SQLITE_ROW {
                rows.append(
                    ErrorEntry(
                        id: sqlite3_column_int64(statement, 0),
                        timestamp: Date(
                            timeIntervalSinceReferenceDate: sqlite3_column_double(statement, 1)),
                        source: try text(in: statement, at: 2),
                        message: try text(in: statement, at: 3),
                        session: sqlite3_column_type(statement, 4) == SQLITE_NULL
                            ? nil : UUID(uuidString: try text(in: statement, at: 4)),
                        environment: sqlite3_column_type(statement, 5) == SQLITE_NULL
                            ? nil : try text(in: statement, at: 5)))
                status = sqlite3_step(statement)
            }
            guard status == SQLITE_DONE else { throw failure }
            return rows
        }
    }

    private func bind(_ text: String?, to statement: OpaquePointer, at index: Int32) throws {
        guard let text else {
            guard sqlite3_bind_null(statement, index) == SQLITE_OK else { throw failure }
            return
        }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        guard let length = Int32(exactly: text.utf8.count) else {
            throw StorageFailure(code: SQLITE_TOOBIG)
        }
        guard sqlite3_bind_text(statement, index, text, length, transient) == SQLITE_OK
        else { throw failure }
    }

    private func text(in statement: OpaquePointer, at index: Int32) throws -> String {
        guard let bytes = sqlite3_column_text(statement, index) else { throw failure }
        let count = Int(sqlite3_column_bytes(statement, index))
        let buffer = UnsafeBufferPointer(start: bytes, count: count)
        guard let value = String(bytes: buffer, encoding: .utf8) else {
            throw StorageFailure(code: SQLITE_CORRUPT)
        }
        return value
    }

    private func execute(_ sql: String) throws {
        guard sqlite3_exec(connection, sql, nil, nil, nil) == SQLITE_OK else {
            throw failure
        }
    }

    private func withStatement<T>(_ sql: String, _ body: (OpaquePointer) throws -> T) throws -> T {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(connection, sql, -1, &statement, nil) == SQLITE_OK, let statement
        else {
            throw failure
        }
        defer { sqlite3_finalize(statement) }
        return try body(statement)
    }
}

// Only locally authored descriptions can be persisted. Service replies and system userInfo
// can contain request data, file paths or text from the editor.
private func diagnosticFailure(
    for error: Error
) -> (message: String, diagnostic: DiagnosticMessage) {
    if let error = error as? DictationError {
        return (error.historyMessage.text, error.historyMessage)
    }
    if let error = error as? TranscriptionHTTP.Failure {
        let reason = HTTPURLResponse.localizedString(forStatusCode: error.status)
        return (
            "The transcription service returned HTTP \(error.status) (\(reason)).",
            "HTTP \(error.status)"
        )
    }
    let failure = error as NSError
    switch failure.domain {
    case NSURLErrorDomain:
        return (
            NSError(domain: NSURLErrorDomain, code: failure.code).localizedDescription,
            "URL error \(failure.code)"
        )
    case NSOSStatusErrorDomain:
        let status = OSStatus(truncatingIfNeeded: failure.code)
        return (
            SecCopyErrorMessageString(status, nil) as String? ?? "System error (\(status)).",
            "OSStatus \(status)"
        )
    case NSCocoaErrorDomain:
        return (
            NSError(domain: NSCocoaErrorDomain, code: failure.code).localizedDescription,
            "Cocoa error \(failure.code)"
        )
    default:
        let message: DiagnosticMessage = "The operation failed (error \(failure.code))."
        return (message.text, message)
    }
}
