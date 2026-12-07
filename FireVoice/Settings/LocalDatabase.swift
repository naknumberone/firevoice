import Foundation
import SQLite3

class LocalDatabase {
    struct StorageFailure: Error { let code: Int32 }
    var failure: StorageFailure {
        StorageFailure(code: sqlite3_extended_errcode(connection))
    }
    let connection: OpaquePointer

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
    }

    deinit { sqlite3_close(connection) }

    func bind(_ text: String?, to statement: OpaquePointer, at index: Int32) throws {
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

    func text(in statement: OpaquePointer, at index: Int32) throws -> String {
        guard let bytes = sqlite3_column_text(statement, index) else { throw failure }
        let count = Int(sqlite3_column_bytes(statement, index))
        let buffer = UnsafeBufferPointer(start: bytes, count: count)
        guard let value = String(bytes: buffer, encoding: .utf8) else {
            throw StorageFailure(code: SQLITE_CORRUPT)
        }
        return value
    }

    func execute(_ sql: String) throws {
        guard sqlite3_exec(connection, sql, nil, nil, nil) == SQLITE_OK else {
            throw failure
        }
    }

    func withStatement<T>(_ sql: String, _ body: (OpaquePointer) throws -> T) throws -> T {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(connection, sql, -1, &statement, nil) == SQLITE_OK, let statement
        else {
            throw failure
        }
        defer { sqlite3_finalize(statement) }
        return try body(statement)
    }
}
