import Foundation
import SQLite3

public enum Kind: String, Sendable, Codable { case file, dir, symlink }

/// One row of `item` (section 4).
public struct Item: Sendable, Equatable {
    public enum State: String, Sendable { case synced, pending, issue, excluded }

    public var path: String
    public var kind: Kind
    public var inode: UInt64?
    public var size: Int64?
    public var mtimeNs: Int64?
    public var md4: String?
    public var fileId: String?
    public var syncId: UInt64?
    public var state: State
    public var issueKind: String?
    public var issueMsg: String?
    public var attempts = 0
    public var retryAt: Int64?

    public init(path: String, kind: Kind, inode: UInt64? = nil, size: Int64? = nil, mtimeNs: Int64? = nil,
                md4: String? = nil, fileId: String? = nil, syncId: UInt64? = nil, state: State,
                issueKind: String? = nil, issueMsg: String? = nil, attempts: Int = 0, retryAt: Int64? = nil) {
        self.path = path
        self.kind = kind
        self.inode = inode
        self.size = size
        self.mtimeNs = mtimeNs
        self.md4 = md4
        self.fileId = fileId
        self.syncId = syncId
        self.state = state
        self.issueKind = issueKind
        self.issueMsg = issueMsg
        self.attempts = attempts
        self.retryAt = retryAt
    }
}

/// The job's base state in SQLite (system SQLite3, WAL). Thread-safe: every call holds one recursive lock.
public final class StateDB: @unchecked Sendable {
    private let db: SQLite
    private let lock = NSRecursiveLock()
    private var depth = 0

    public init(url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        db = try SQLite(path: url.path)
        try db.exec("""
            PRAGMA journal_mode = WAL;
            PRAGMA synchronous = NORMAL;
            CREATE TABLE IF NOT EXISTS item (
              path        TEXT PRIMARY KEY,
              kind        TEXT NOT NULL,
              inode       INTEGER,
              size        INTEGER,
              mtime_ns    INTEGER,
              md4         TEXT,
              file_id     TEXT,
              sync_id     INTEGER,
              state       TEXT NOT NULL,
              issue_kind  TEXT,
              issue_msg   TEXT,
              attempts    INTEGER DEFAULT 0,
              retry_at    INTEGER
            );
            CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value TEXT);
            """)
    }

    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    /// Runs `body` in one transaction, rolled back when it throws. Nested calls join the outer transaction.
    public func transaction<T>(_ body: () throws -> T) throws -> T {
        try locked {
            if depth > 0 { return try body() }
            try db.exec("BEGIN IMMEDIATE")
            depth += 1
            defer { depth -= 1 }
            do {
                let result = try body()
                try db.exec("COMMIT")
                return result
            } catch {
                try? db.exec("ROLLBACK")
                throw error
            }
        }
    }

    /// `path` and everything below it, as a range on the primary key ('0' is the byte after '/'), so it uses the
    /// index instead of scanning the table. Not for "" (everything).
    private static let tree = "(path = ?1 OR (path >= ?1 || '/' AND path < ?1 || '0'))"

    private static let columns = "path, kind, inode, size, mtime_ns, md4, file_id, sync_id, state, issue_kind, issue_msg, attempts, retry_at"

    public func upsert(_ item: Item) throws {
        try locked {
            _ = try db.query("INSERT OR REPLACE INTO item (\(Self.columns)) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?)", [
                .text(normalizedPath(item.path)), .text(item.kind.rawValue), .int(item.inode.map { Int64(bitPattern: $0) }),
                .int(item.size), .int(item.mtimeNs), .text(item.md4), .text(item.fileId),
                .int(item.syncId.map { Int64(bitPattern: $0) }), .text(item.state.rawValue), .text(item.issueKind),
                .text(item.issueMsg), .int(Int64(item.attempts)), .int(item.retryAt),
            ])
        }
    }

    public func item(_ path: String) throws -> Item? {
        try items("WHERE path = ?", [.text(normalizedPath(path))]).first
    }

    public func all() throws -> [Item] { try items("", []) }

    public var isEmpty: Bool { (try? locked { try db.query("SELECT 1 FROM item LIMIT 1").isEmpty }) ?? true }

    public func items(state: Item.State) throws -> [Item] { try items("WHERE state = ?", [.text(state.rawValue)]) }

    /// The item at `path` and everything below it; everything for "".
    public func items(under path: String) throws -> [Item] {
        let p = normalizedPath(path)
        return p.isEmpty ? try all() : try items("WHERE \(Self.tree)", [.text(p)])
    }

    public func delete(_ path: String) throws {
        try locked { _ = try db.query("DELETE FROM item WHERE path = ?", [.text(normalizedPath(path))]) }
    }

    /// Deletes `path` and everything below it (a removed dir); everything for "".
    public func deleteTree(_ path: String) throws {
        try locked {
            let p = normalizedPath(path)
            _ = try p.isEmpty ? db.query("DELETE FROM item") : db.query("DELETE FROM item WHERE \(Self.tree)", [.text(p)])
        }
    }

    /// Renames `from` and everything below it to `to`, replacing the rows at the paths the moved tree takes. Other
    /// rows below `to` stay (a new file waiting in the renamed dir).
    public func move(_ from: String, to: String) throws {
        let (f, t) = (normalizedPath(from), normalizedPath(to))
        try transaction {
            _ = try db.query("""
                DELETE FROM item WHERE path IN (SELECT ?2 || substr(path, length(?1) + 1) FROM item WHERE \(Self.tree))
                """, [.text(f), .text(t)])
            _ = try db.query("""
                UPDATE item SET path = ?2 || substr(path, length(?1) + 1) WHERE \(Self.tree)
                """, [.text(f), .text(t)])
        }
    }

    /// issue_kind -> count of items in state issue.
    public func issueCounts() throws -> [String: Int] {
        try locked {
            var counts: [String: Int] = [:]
            for row in try db.query("SELECT issue_kind, count(*) FROM item WHERE state = 'issue' GROUP BY issue_kind") {
                counts[row[0].text ?? "unknown"] = Int(row[1].int ?? 0)
            }
            return counts
        }
    }

    public func setMeta(_ key: String, _ value: String?) throws {
        try locked {
            if let value { _ = try db.query("INSERT OR REPLACE INTO meta (key, value) VALUES (?, ?)", [.text(key), .text(value)]) }
            else { _ = try db.query("DELETE FROM meta WHERE key = ?", [.text(key)]) }
        }
    }

    public func meta(_ key: String) throws -> String? {
        try locked { try db.query("SELECT value FROM meta WHERE key = ?", [.text(key)]).first?[0].text }
    }

    private func items(_ whereClause: String, _ args: [SQLite.Value]) throws -> [Item] {
        try locked {
            try db.query("SELECT \(Self.columns) FROM item \(whereClause) ORDER BY path", args).map { r in
                Item(path: r[0].text ?? "", kind: Kind(rawValue: r[1].text ?? "") ?? .file,
                     inode: r[2].int.map { UInt64(bitPattern: $0) }, size: r[3].int, mtimeNs: r[4].int, md4: r[5].text,
                     fileId: r[6].text, syncId: r[7].int.map { UInt64(bitPattern: $0) },
                     state: Item.State(rawValue: r[8].text ?? "") ?? .pending, issueKind: r[9].text, issueMsg: r[10].text,
                     attempts: Int(r[11].int ?? 0), retryAt: r[12].int)
            }
        }
    }
}

/// The smallest SQLite wrapper that works: open, exec, query with bindings (statements prepared once, cached).
/// Not thread-safe on its own; StateDB serializes access.
final class SQLite {
    enum Value: Equatable {
        case null, integer(Int64), string(String)
        static func int(_ v: Int64?) -> Value { v.map { .integer($0) } ?? .null }
        static func text(_ v: String?) -> Value { v.map { .string($0) } ?? .null }
        var int: Int64? { if case .integer(let v) = self { v } else { nil } }
        var text: String? { if case .string(let v) = self { v } else { nil } }
    }

    private var db: OpaquePointer?
    private var statements: [String: OpaquePointer] = [:]

    init(path: String) throws {
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK else {
            // deinit still runs (every property has a value) and closes the handle once.
            throw EngineError("cannot open \(path): \(String(cString: sqlite3_errmsg(db)))")
        }
        sqlite3_busy_timeout(db, 5000)
    }

    deinit {
        for s in statements.values { sqlite3_finalize(s) }
        sqlite3_close_v2(db)
    }

    private func check(_ rc: Int32) throws {
        if rc != SQLITE_OK && rc != SQLITE_ROW && rc != SQLITE_DONE {
            throw EngineError("sqlite: \(String(cString: sqlite3_errmsg(db)))")
        }
    }

    func exec(_ sql: String) throws { try check(sqlite3_exec(db, sql, nil, nil, nil)) }

    func query(_ sql: String, _ args: [Value] = []) throws -> [[Value]] {
        let stmt: OpaquePointer
        if let cached = statements[sql] {
            stmt = cached
        } else {
            var s: OpaquePointer?
            try check(sqlite3_prepare_v2(db, sql, -1, &s, nil))
            stmt = s!
            statements[sql] = stmt
        }
        defer {
            sqlite3_reset(stmt)
            sqlite3_clear_bindings(stmt)
        }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (i, a) in args.enumerated() {
            let idx = Int32(i + 1)
            switch a {
            case .null: try check(sqlite3_bind_null(stmt, idx))
            case .integer(let v): try check(sqlite3_bind_int64(stmt, idx, v))
            case .string(let v): try check(sqlite3_bind_text(stmt, idx, v, -1, transient))
            }
        }
        var rows: [[Value]] = []
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else { try check(rc); break }
            rows.append((0..<sqlite3_column_count(stmt)).map { c in
                switch sqlite3_column_type(stmt, c) {
                case SQLITE_INTEGER: .integer(sqlite3_column_int64(stmt, c))
                case SQLITE_NULL: .null
                default: .string(String(cString: sqlite3_column_text(stmt, c)))
                }
            })
        }
        return rows
    }
}
