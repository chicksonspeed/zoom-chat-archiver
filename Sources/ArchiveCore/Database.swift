import Foundation
import SQLite3

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

public enum SQLValue: Equatable {
    case null
    case int(Int64)
    case real(Double)
    case text(String)
    case blob(Data)
}

public protocol SQLBindable { var sqlValue: SQLValue { get } }
extension Int: SQLBindable { public var sqlValue: SQLValue { .int(Int64(self)) } }
extension Int64: SQLBindable { public var sqlValue: SQLValue { .int(self) } }
extension UInt64: SQLBindable { public var sqlValue: SQLValue { .int(Int64(bitPattern: self)) } }
extension Double: SQLBindable { public var sqlValue: SQLValue { .real(self) } }
extension String: SQLBindable { public var sqlValue: SQLValue { .text(self) } }
extension Data: SQLBindable { public var sqlValue: SQLValue { .blob(self) } }
extension Bool: SQLBindable { public var sqlValue: SQLValue { .int(self ? 1 : 0) } }
extension Optional: SQLBindable where Wrapped: SQLBindable {
    public var sqlValue: SQLValue { self?.sqlValue ?? .null }
}

public struct Row {
    fileprivate var values: [String: SQLValue]
    public func string(_ k: String) -> String? { if case .text(let s) = values[k] { return s }; return nil }
    public func int(_ k: String) -> Int? {
        switch values[k] { case .int(let i): return Int(i); case .real(let d): return Int(d); default: return nil }
    }
    public func double(_ k: String) -> Double? {
        switch values[k] { case .real(let d): return d; case .int(let i): return Double(i); default: return nil }
    }
    public func data(_ k: String) -> Data? { if case .blob(let d) = values[k] { return d }; return nil }
}

/// Minimal SQLite wrapper. Not thread-safe; owned by the ArchiveEngine actor.
public final class Database {
    private var db: OpaquePointer?
    public let url: URL

    public init(url: URL) throws {
        self.url = url
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else {
            let msg = db.map { String(cString: sqlite3_errmsg($0)) } ?? "open failed"
            sqlite3_close(db)
            throw ArchiveError.database(msg)
        }
        sqlite3_busy_timeout(db, 5000)
        try exec("PRAGMA journal_mode=WAL")
        try exec("PRAGMA synchronous=FULL")
        try exec("PRAGMA foreign_keys=ON")
    }

    deinit { sqlite3_close(db) }

    public func close() {
        sqlite3_close(db)
        db = nil
    }

    public func exec(_ sql: String) throws {
        var err: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(db, sql, nil, nil, &err) != SQLITE_OK {
            let msg = err.map { String(cString: $0) } ?? "unknown"
            sqlite3_free(err)
            throw ArchiveError.database("\(msg) — \(sql.prefix(120))")
        }
    }

    @discardableResult
    public func run(_ sql: String, _ args: SQLBindable...) throws -> Int {
        try runArgs(sql, args)
    }

    @discardableResult
    public func runArgs(_ sql: String, _ args: [SQLBindable]) throws -> Int {
        let stmt = try prepare(sql, args)
        defer { sqlite3_finalize(stmt) }
        let rc = sqlite3_step(stmt)
        guard rc == SQLITE_DONE || rc == SQLITE_ROW else { throw ArchiveError.database(errmsg + " — " + sql.prefix(120)) }
        return Int(sqlite3_changes(db))
    }

    public func query(_ sql: String, _ args: SQLBindable...) throws -> [Row] {
        let stmt = try prepare(sql, args)
        defer { sqlite3_finalize(stmt) }
        var rows: [Row] = []
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else { throw ArchiveError.database(errmsg) }
            var values: [String: SQLValue] = [:]
            for i in 0..<sqlite3_column_count(stmt) {
                let name = String(cString: sqlite3_column_name(stmt, i))
                switch sqlite3_column_type(stmt, i) {
                case SQLITE_INTEGER: values[name] = .int(sqlite3_column_int64(stmt, i))
                case SQLITE_FLOAT: values[name] = .real(sqlite3_column_double(stmt, i))
                case SQLITE_TEXT: values[name] = .text(String(cString: sqlite3_column_text(stmt, i)))
                case SQLITE_BLOB:
                    let n = Int(sqlite3_column_bytes(stmt, i))
                    values[name] = .blob(n == 0 ? Data() : Data(bytes: sqlite3_column_blob(stmt, i), count: n))
                default: values[name] = .null
                }
            }
            rows.append(Row(values: values))
        }
        return rows
    }

    public func transaction<T>(_ body: () throws -> T) throws -> T {
        try exec("BEGIN IMMEDIATE")
        do {
            let v = try body()
            try exec("COMMIT")
            return v
        } catch {
            try? exec("ROLLBACK")
            throw error
        }
    }

    public func quickCheck() -> Bool {
        (try? query("PRAGMA quick_check").first?.string("quick_check")) == "ok"
    }

    private var errmsg: String { String(cString: sqlite3_errmsg(db)) }

    private func prepare(_ sql: String, _ args: [SQLBindable]) throws -> OpaquePointer? {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw ArchiveError.database(errmsg + " — " + sql.prefix(120))
        }
        for (i, a) in args.enumerated() {
            let idx = Int32(i + 1)
            switch a.sqlValue {
            case .null: sqlite3_bind_null(stmt, idx)
            case .int(let v): sqlite3_bind_int64(stmt, idx, v)
            case .real(let v): sqlite3_bind_double(stmt, idx, v)
            case .text(let v): sqlite3_bind_text(stmt, idx, v, -1, SQLITE_TRANSIENT)
            case .blob(let v):
                _ = v.withUnsafeBytes { sqlite3_bind_blob(stmt, idx, $0.baseAddress, Int32(v.count), SQLITE_TRANSIENT) }
            }
        }
        return stmt
    }
}

enum Schema {
    static let version = 1

    static func migrate(_ db: Database) throws {
        let current = try db.query("PRAGMA user_version").first?.int("user_version") ?? 0
        guard current < version else { return }
        try db.transaction {
            try db.exec("""
            CREATE TABLE IF NOT EXISTS meetings(
              id TEXT PRIMARY KEY,
              num INTEGER NOT NULL UNIQUE,
              zoom_meeting_id TEXT,
              title TEXT NOT NULL,
              meeting_start TEXT,
              source_rel_path TEXT NOT NULL UNIQUE,
              source_abs_path TEXT NOT NULL,
              archive_dir TEXT NOT NULL UNIQUE,
              first_observed TEXT NOT NULL,
              last_observed TEXT NOT NULL,
              last_changed TEXT,
              last_source_size INTEGER,
              last_source_mtime INTEGER,
              last_source_inode INTEGER,
              analyzed_through_seq INTEGER NOT NULL DEFAULT 0,
              master_record_count INTEGER NOT NULL DEFAULT 0,
              missing_count INTEGER NOT NULL DEFAULT 0,
              changed_count INTEGER NOT NULL DEFAULT 0,
              still_missing_count INTEGER NOT NULL DEFAULT 0,
              audit_log_len INTEGER NOT NULL DEFAULT 0,
              audit_log_sha256 TEXT
            );
            CREATE TABLE IF NOT EXISTS snapshots(
              id TEXT PRIMARY KEY,
              meeting_id TEXT NOT NULL REFERENCES meetings(id),
              seq INTEGER NOT NULL,
              captured_at TEXT NOT NULL,
              source_path TEXT NOT NULL,
              source_mtime TEXT,
              size INTEGER NOT NULL,
              sha256 TEXT NOT NULL,
              prev_sha256 TEXT,
              prev_chain_hash TEXT,
              chain_hash TEXT NOT NULL,
              archive_path TEXT NOT NULL,
              sidecar_sha256 TEXT NOT NULL,
              record_count INTEGER NOT NULL,
              -- ordered record keys, packed 12 bytes each (8-byte fingerprint prefix + UInt32 occurrence)
              members BLOB NOT NULL,
              recovered INTEGER NOT NULL DEFAULT 0,
              UNIQUE(meeting_id, seq)
            );
            CREATE TRIGGER IF NOT EXISTS snapshots_immutable_update BEFORE UPDATE ON snapshots
              BEGIN SELECT RAISE(ABORT, 'snapshots are immutable'); END;
            CREATE TRIGGER IF NOT EXISTS snapshots_immutable_delete BEFORE DELETE ON snapshots
              BEGIN SELECT RAISE(ABORT, 'snapshots are immutable'); END;
            -- One row per distinct chat record ever observed in a meeting. Raw text is kept only for
            -- records that went missing; everything else lives in the archive files.
            CREATE TABLE IF NOT EXISTS records(
              meeting_num INTEGER NOT NULL,
              fingerprint BLOB NOT NULL,
              occurrence INTEGER NOT NULL,
              kind TEXT NOT NULL,
              timestamp TEXT,
              sender TEXT,
              recipient TEXT,
              is_direct INTEGER NOT NULL DEFAULT 0,
              first_seen_seq INTEGER NOT NULL,
              raw BLOB,
              PRIMARY KEY(meeting_num, fingerprint, occurrence)
            ) WITHOUT ROWID;
            CREATE TABLE IF NOT EXISTS missing_events(
              meeting_num INTEGER NOT NULL,
              fingerprint BLOB NOT NULL,
              occurrence INTEGER NOT NULL,
              kind TEXT NOT NULL,
              last_seen_seq INTEGER NOT NULL,
              first_missing_seq INTEGER NOT NULL,
              reappeared_seq INTEGER,
              detected_at TEXT NOT NULL,
              PRIMARY KEY(meeting_num, fingerprint, occurrence, first_missing_seq)
            ) WITHOUT ROWID;
            CREATE TABLE IF NOT EXISTS artifacts(
              rel_path TEXT PRIMARY KEY,
              meeting_id TEXT NOT NULL REFERENCES meetings(id),
              sha256 TEXT NOT NULL,
              created_at TEXT NOT NULL
            );
            CREATE INDEX IF NOT EXISTS idx_snapshots_meeting ON snapshots(meeting_id, seq);
            PRAGMA user_version = \(version);
            """)
        }
    }
}
