import Foundation
import SQLite3

/// Minimal sqlite3 wrapper (~150 lines): open, exec, prepared statements,
/// transactions. Everything SQL-shaped in the app goes through this —
/// deliberately not GRDB/SwiftData (zero-dep tradition, FTS5 virtual tables
/// and explicit migrations want raw SQL; see docs/DESIGN_RAG.md §5.1).
enum DBError: Error { case open(String), prepare(String), step(String) }

final class DB {
    private var handle: OpaquePointer?

    init(path: String) throws {
        guard sqlite3_open_v2(path, &handle,
                              SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX,
                              nil) == SQLITE_OK else {
            throw DBError.open(String(cString: sqlite3_errmsg(handle)))
        }
        sqlite3_busy_timeout(handle, 5000)
        try exec("PRAGMA journal_mode = WAL")
        try exec("PRAGMA foreign_keys = ON")
        try exec("PRAGMA synchronous = NORMAL")
    }

    deinit { sqlite3_close_v2(handle) }

    var isOpen: Bool { handle != nil }
    var lastInsertRowId: Int { Int(sqlite3_last_insert_rowid(handle)) }

    @discardableResult
    func exec(_ sql: String) throws -> DB {
        var err: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(handle, sql, nil, nil, &err) != SQLITE_OK {
            let msg = err.map { String(cString: $0) } ?? sql
            if err != nil { sqlite3_free(err) }
            throw DBError.prepare(msg)
        }
        return self
    }

    func transaction(_ body: (DB) throws -> Void) throws {
        try exec("BEGIN IMMEDIATE")
        do {
            try body(self)
            try exec("COMMIT")
        } catch {
            _ = try? exec("ROLLBACK")
            throw error
        }
    }

    /// One prepared statement; rebindable via the `bind*` methods.
    final class Stmt {
        fileprivate var st: OpaquePointer?
        fileprivate let db: DB

        init(_ db: DB, _ sql: String) throws {
            self.db = db
            guard sqlite3_prepare_v2(db.handle, sql, -1, &st, nil) == SQLITE_OK else {
                throw DBError.prepare(String(cString: sqlite3_errmsg(db.handle)))
            }
        }

        deinit { sqlite3_finalize(st) }

        @discardableResult
        func bind(_ i: Int, _ v: String) -> Stmt {
            sqlite3_bind_text(st, Int32(i), v, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            return self
        }
        @discardableResult
        func bind(_ i: Int, _ v: Int) -> Stmt { sqlite3_bind_int64(st, Int32(i), Int64(v)); return self }
        @discardableResult
        func bind(_ i: Int, _ v: Double) -> Stmt { sqlite3_bind_double(st, Int32(i), v); return self }
        @discardableResult
        func bind(_ i: Int, _ v: Data?) -> Stmt {
            if let v {
                v.withUnsafeBytes { raw in
                    _ = sqlite3_bind_blob(st, Int32(i), raw.baseAddress, Int32(v.count),
                                          unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                }
            } else { sqlite3_bind_null(st, Int32(i)) }
            return self
        }
        @discardableResult
        func bind(_ i: Int, _ v: String?) -> Stmt {
            if let v { bind(i, v) } else { sqlite3_bind_null(st, Int32(i)) }
            return self
        }
        @discardableResult
        func bind(_ i: Int, _ v: Double?) -> Stmt {
            if let v { bind(i, v) } else { sqlite3_bind_null(st, Int32(i)) }
            return self
        }

        /// Runs the statement once per row; `row` gets 0-based column access.
        /// Call `reset()` between runs when rebinding.
        func each(_ row: (Row) -> Void) throws {
            var rc: Int32
            repeat {
                rc = sqlite3_step(st)
                switch rc {
                case SQLITE_ROW:
                    row(Row(st: st))
                case SQLITE_DONE:
                    break
                default:
                    throw DBError.step(String(cString: sqlite3_errmsg(db.handle)))
                }
            } while rc == SQLITE_ROW
        }

        /// For row-less statements (INSERT/UPDATE/DELETE): step once, report
        /// the number of changed rows.
        @discardableResult
        func run() throws -> Int {
            let rc = sqlite3_step(st)
            let changes = Int(sqlite3_changes(db.handle))
            sqlite3_reset(st)
            if rc != SQLITE_DONE && rc != SQLITE_ROW {
                throw DBError.step(String(cString: sqlite3_errmsg(db.handle)))
            }
            return changes
        }

        func reset() { sqlite3_reset(st) }
    }

    func stmt(_ sql: String) throws -> Stmt { try Stmt(self, sql) }

    /// Column access for one stepped row.
    struct Row {
        fileprivate let st: OpaquePointer?
        var count: Int32 { sqlite3_column_count(st) }
        func string(_ i: Int32) -> String? {
            sqlite3_column_text(st, i).map { String(cString: $0) }
        }
        func int(_ i: Int32) -> Int { Int(sqlite3_column_int64(st, i)) }
        func double(_ i: Int32) -> Double { sqlite3_column_double(st, i) }
        func data(_ i: Int32) -> Data? {
            let n = sqlite3_column_bytes(st, i)
            guard n > 0, let p = sqlite3_column_blob(st, i) else { return nil }
            return Data(bytes: p, count: Int(n))
        }
        func optional<T>(_ i: Int32, _ f: (Int32) -> T?) -> T? {
            sqlite3_column_type(st, i) == SQLITE_NULL ? nil : f(i)
        }
    }

}