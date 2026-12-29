import Foundation
import SQLite3

/// Shared read-only SQLite3 helper used by agent log adapters (`AgyLogAdapter`, `CodexLogAdapter`)
/// to query sidecar databases safely without creating files, taking write locks, or blocking indefinitely.
internal enum SQLiteReadOnly {
    private static let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    /// Opens an existing SQLite database in read-only, lock-free-handle mode (`SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX`),
    /// configures a bounded `busy_timeout`, runs `body`, and deterministically closes the handle.
    static func withDatabase<T>(
        atPath path: String,
        busyTimeoutMs: Int32 = 50,
        _ body: (OpaquePointer) -> T?
    ) -> T? {
        guard FileManager.default.fileExists(atPath: path) else { return nil }

        var db: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX
        guard sqlite3_open_v2(path, &db, flags, nil) == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            return nil
        }
        defer { sqlite3_close(db) }

        if busyTimeoutMs > 0 {
            sqlite3_busy_timeout(db, busyTimeoutMs)
        }
        return body(db)
    }

    /// Prepares `sql` against `db`, runs `body`, and deterministically finalizes the statement.
    static func withStatement<T>(
        db: OpaquePointer,
        sql: String,
        _ body: (OpaquePointer) -> T?
    ) -> T? {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return nil
        }
        defer { sqlite3_finalize(stmt) }
        return body(stmt)
    }

    /// Binds a UTF-8 Swift `String` to a 1-based SQLite parameter index.
    @discardableResult
    static func bindText(_ stmt: OpaquePointer, index: Int32, value: String) -> Bool {
        sqlite3_bind_text(stmt, index, value, -1, sqliteTransient) == SQLITE_OK
    }

    /// Reads a UTF-8 string from a 0-based SQLite result column, returning `nil` for SQL `NULL`.
    static func columnString(_ stmt: OpaquePointer, index: Int32) -> String? {
        guard let ptr = sqlite3_column_text(stmt, index) else { return nil }
        return String(cString: ptr)
    }
}
