import Foundation
import SQLite3

/// Ordinary SQLite storage, with account-scoped records, audit and durable outbox.
/// The caller supplies the application's ordinary data URL and current account scope.
public final class AccountLedgerStore: @unchecked Sendable {
    private var db: OpaquePointer?
    private let lock = NSRecursiveLock()
    private let owner: @Sendable () -> String
    private var depth = 0
    private var changed = false
    public var onChanged: (@Sendable () -> Void)?
    private let encoder: JSONEncoder = { let result = JSONEncoder(); result.outputFormatting = [.sortedKeys]; return result }()
    private let decoder = JSONDecoder()
    public var scope: String { owner() }

    public init(url: URL, owner: @escaping @Sendable () -> String) throws {
        self.owner = owner
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else {
            if let db { sqlite3_close(db) }; db = nil
            throw AccountLedgerError.invalid("无法打开账本数据库。")
        }
        let schema = """
        PRAGMA journal_mode=WAL; PRAGMA foreign_keys=ON; PRAGMA busy_timeout=5000;
        CREATE TABLE IF NOT EXISTS records(owner TEXT NOT NULL,collection TEXT NOT NULL,id TEXT NOT NULL,book_id TEXT NOT NULL,revision_id TEXT NOT NULL,payload TEXT NOT NULL,deleted INTEGER NOT NULL DEFAULT 0,PRIMARY KEY(owner,collection,id));
        CREATE INDEX IF NOT EXISTS by_book ON records(owner,collection,book_id);
        CREATE TABLE IF NOT EXISTS revisions(owner TEXT NOT NULL,revision_id TEXT NOT NULL,collection TEXT NOT NULL,id TEXT NOT NULL,payload TEXT NOT NULL,PRIMARY KEY(owner,revision_id));
        CREATE TABLE IF NOT EXISTS requests(owner TEXT NOT NULL,request_id TEXT NOT NULL,collection TEXT NOT NULL,id TEXT NOT NULL,payload TEXT NOT NULL,PRIMARY KEY(owner,request_id));
        CREATE TABLE IF NOT EXISTS outbox(owner TEXT NOT NULL,collection TEXT NOT NULL,id TEXT NOT NULL,revision_id TEXT NOT NULL,request_id TEXT NOT NULL,deleted INTEGER NOT NULL,PRIMARY KEY(owner,collection,id));
        CREATE TABLE IF NOT EXISTS conflicts(owner TEXT NOT NULL,collection TEXT NOT NULL,id TEXT NOT NULL,version INTEGER NOT NULL,payload TEXT NOT NULL,deleted INTEGER NOT NULL,PRIMARY KEY(owner,collection,id));
        """
        guard sqlite3_exec(db, schema, nil, nil, nil) == SQLITE_OK else { sqlite3_close(db); db = nil; throw AccountLedgerError.invalid("无法初始化账本数据库。") }
    }
    deinit { sqlite3_close(db) }
    private func statement(_ sql: String, _ arguments: [String]) throws -> OpaquePointer {
        var result: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &result, nil) == SQLITE_OK, let result else { throw AccountLedgerError.invalid("账本数据库语句无效。") }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (index, argument) in arguments.enumerated() {
            guard sqlite3_bind_text(result, Int32(index + 1), argument, -1, transient) == SQLITE_OK else { sqlite3_finalize(result); throw AccountLedgerError.invalid("账本数据库参数无效。") }
        }
        return result
    }
    private func execute(_ sql: String, _ arguments: [String] = []) throws {
        let query = try statement(sql, arguments); defer { sqlite3_finalize(query) }
        guard sqlite3_step(query) == SQLITE_DONE else { throw AccountLedgerError.invalid("账本保存失败，操作已保留。") }
    }
    private func rows(_ sql: String, _ arguments: [String]) throws -> [[String: String]] {
        let query = try statement(sql, arguments); defer { sqlite3_finalize(query) }
        var result: [[String: String]] = []
        while true {
            let step = sqlite3_step(query)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW else { throw AccountLedgerError.invalid("账本读取失败。") }
            var row: [String: String] = [:]
            for index in 0..<sqlite3_column_count(query) {
                if let pointer = sqlite3_column_text(query, index) { row[String(cString: sqlite3_column_name(query, index))] = String(cString: pointer) }
            }
            result.append(row)
        }
        return result
    }
    private func decode(_ row: [String: String]) throws -> [String: ConnorJSONValue] {
        guard let payload = row["payload"]?.data(using: .utf8) else { throw AccountLedgerError.invalid("账务内容缺失。") }
        return try decoder.decode([String: ConnorJSONValue].self, from: payload)
    }
    private func json(_ value: [String: ConnorJSONValue]) throws -> String { String(decoding: try encoder.encode(value), as: UTF8.self) }
    public func transaction<T>(_ body: () throws -> T) throws -> T {
        lock.lock(); defer { lock.unlock() }
        let outer = depth == 0; let originalOwner = owner()
        if outer { try execute("BEGIN IMMEDIATE") }
        depth += 1; defer { depth -= 1 }
        do {
            let result = try body()
            guard originalOwner == owner() else { throw AccountLedgerError.invalid("账号已切换，请重试。") }
            if outer { try execute("COMMIT"); if changed { changed = false; onChanged?() } }
            return result
        } catch { if outer { try? execute("ROLLBACK"); changed = false }; throw error }
    }
    public func get(collection: String, id: String) throws -> [String: ConnorJSONValue]? {
        lock.lock(); defer { lock.unlock() }
        return try rows("SELECT payload FROM records WHERE owner=? AND collection=? AND id=? AND deleted=0", [owner(), collection, id]).first.map(decode)
    }
    public func list(collection: String, bookID: String? = nil) throws -> [[String: ConnorJSONValue]] {
        lock.lock(); defer { lock.unlock() }
        return try rows("SELECT payload FROM records WHERE owner=? AND collection=? AND deleted=0" + (bookID == nil ? " ORDER BY id" : " AND book_id=? ORDER BY id"), [owner(), collection] + (bookID.map { [$0] } ?? [])).map(decode)
    }
    public func history(collection: String, id: String) throws -> [[String: ConnorJSONValue]] {
        lock.lock(); defer { lock.unlock() }
        return try rows("SELECT payload FROM revisions WHERE owner=? AND collection=? AND id=? ORDER BY rowid", [owner(), collection, id]).map(decode)
    }
    public func save(collection: String, value: [String: ConnorJSONValue], requestID: String, deleted: Bool = false) throws {
        try AccountLedgerContract.validate(collection: collection, value: value)
        guard !requestID.isEmpty, requestID.utf8.count <= 128 else { throw AccountLedgerError.invalid("请求标识无效。") }
        try transaction {
            let account = owner(); let id = AccountLedgerContract.text(value, "id"); let revision = AccountLedgerContract.text(value, "revisionId"); let payload = try json(value)
            if let prior = try rows("SELECT collection,id,payload FROM requests WHERE owner=? AND request_id=?", [account, requestID]).first {
                guard prior["collection"] == collection, prior["id"] == id, try decode(prior) == value else { throw AccountLedgerError.invalid("同一请求不能改变内容。") }; return
            }
            guard try rows("SELECT 1 FROM conflicts WHERE owner=? AND collection=? AND id=?", [account, collection, id]).isEmpty else { throw AccountLedgerError.invalid("存在版本冲突，请先核对。") }
            let prior = try rows("SELECT revision_id,deleted FROM records WHERE owner=? AND collection=? AND id=?", [account, collection, id]).first
            guard prior?["deleted"] != "1", (prior?["revision_id"] ?? "") == AccountLedgerContract.text(value, "parentRevisionId") else { throw AccountLedgerError.invalid("记录已变化或删除，请重新核对。") }
            try execute("INSERT OR IGNORE INTO revisions(owner,revision_id,collection,id,payload) VALUES(?,?,?,?,?)", [account, revision, collection, id, payload])
            try execute("INSERT OR REPLACE INTO records(owner,collection,id,book_id,revision_id,payload,deleted) VALUES(?,?,?,?,?,?,?)", [account, collection, id, AccountLedgerContract.text(value, "bookId"), revision, payload, deleted ? "1" : "0"])
            try execute("INSERT INTO requests(owner,request_id,collection,id,payload) VALUES(?,?,?,?,?)", [account, requestID, collection, id, payload])
            try execute("INSERT OR REPLACE INTO outbox(owner,collection,id,revision_id,request_id,deleted) VALUES(?,?,?,?,?,?)", [account, collection, id, revision, requestID, deleted ? "1" : "0"])
            changed = true
        }
    }
}
