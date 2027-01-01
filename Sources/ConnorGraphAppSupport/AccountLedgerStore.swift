import Foundation
import SQLite3

/// Ordinary SQLite storage, with account-scoped records, audit and durable outbox.
/// The caller supplies the application's ordinary data URL and current account scope.
public final class AccountLedgerStore: @unchecked Sendable {
    private var db: OpaquePointer?
    private let lock = NSRecursiveLock()
    private let currentOwner: @Sendable () -> String
    private let currentContext: @Sendable () -> String
    private var binding: (owner: String, stamp: String)?
    private var depth = 0
    private var changed = false
    private var budgetAlertClaims: [String: AccountLedgerBudgetAlertClaim] = [:]
    public var onChanged: (@Sendable () -> Void)?
    private let encoder: JSONEncoder = { let result = JSONEncoder(); result.outputFormatting = [.sortedKeys]; return result }()
    private let decoder = JSONDecoder()
    public var scope: String { lock.lock(); defer { lock.unlock() }; return owner() }
    public var contextStamp: String { lock.lock(); defer { lock.unlock() }; return currentContext() }
    private func owner() -> String { binding?.owner ?? currentOwner() }
    private func validateBinding() throws {
        if let binding { guard binding.owner == currentOwner(), binding.stamp == currentContext() else { throw AccountLedgerError.invalid("账号会话已变化，请重新打开财务操作。") } }
    }
    public func inContext<T>(expected: String? = nil, _ body: () throws -> T) throws -> T {
        lock.lock(); defer { lock.unlock() }
        let prior = binding
        if let prior {
            guard expected == nil || expected == prior.stamp else { throw AccountLedgerError.invalid("账号会话已变化。") }
            try validateBinding(); let result = try body(); try validateBinding(); return result
        }
        let stamp = currentContext(); let account = currentOwner()
        guard !stamp.isEmpty, currentContext() == stamp, currentOwner() == account, expected == nil || expected == stamp else { throw AccountLedgerError.invalid("账号会话正在变化，请重新打开财务操作。") }
        binding = (account, stamp); defer { binding = prior }
        let result = try body(); try validateBinding(); return result
    }

    public init(url: URL, owner: @escaping @Sendable () -> String, context: (@Sendable () -> String)? = nil) throws {
        self.currentOwner = owner
        self.currentContext = context ?? owner
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else {
            if let db { sqlite3_close(db) }; db = nil
            throw AccountLedgerError.invalid("无法打开账本数据库。")
        }
        let schema = """
        PRAGMA journal_mode=WAL; PRAGMA foreign_keys=ON; PRAGMA busy_timeout=5000;
        CREATE TABLE IF NOT EXISTS ledger_home_local(owner TEXT NOT NULL,book TEXT NOT NULL,payload TEXT NOT NULL,PRIMARY KEY(owner,book));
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
        try validateBinding()
        var result: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &result, nil) == SQLITE_OK, let result else { throw AccountLedgerError.invalid("账本数据库语句无效。") }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (index, argument) in arguments.enumerated() {
            guard sqlite3_bind_text(result, Int32(index + 1), argument, -1, transient) == SQLITE_OK else { sqlite3_finalize(result); throw AccountLedgerError.invalid("账本数据库参数无效。") }
        }
        return result
    }
    func readHome(_ book:String,stamp:String) throws -> HomeLocalState {
        try inContext(expected:stamp) {
            guard let payload = try rows("SELECT payload FROM ledger_home_local WHERE owner=? AND book=?",[owner(),book]).first?["payload"] else { return HomeLocalState() }
            return try JSONDecoder().decode(HomeLocalState.self,from:Data(payload.utf8))
        }
    }
    func saveHome(_ state:HomeLocalState,book:String,stamp:String) throws {
        try inContext(expected:stamp) {
            let raw = String(decoding:try JSONEncoder().encode(state),as:UTF8.self)
            try execute("INSERT OR REPLACE INTO ledger_home_local(owner,book,payload) VALUES(?,?,?)",[owner(),book,raw])
        }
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
        return try inContext {
            lock.lock(); defer { lock.unlock() }
            let outer = depth == 0; let originalOwner = owner()
            if outer { try execute("BEGIN IMMEDIATE") }
            depth += 1; defer { depth -= 1 }
            do {
                let result = try body()
                guard originalOwner == owner() else { throw AccountLedgerError.invalid("账号已切换，请重试。") }
                if outer { try execute("COMMIT"); if changed { changed = false; onChanged?() } }
                return result
            } catch { if outer { sqlite3_exec(db, "ROLLBACK", nil, nil, nil); changed = false }; throw error }

        }
    }
    public func get(collection: String, id: String) throws -> [String: ConnorJSONValue]? {
        return try inContext {
            lock.lock(); defer { lock.unlock() }
            return try rows("SELECT payload FROM records WHERE owner=? AND collection=? AND id=? AND deleted=0", [owner(), collection, id]).first.map(decode)

        }
    }
    func sourceIdentityOccupied(_ id: String) throws -> Bool {
        try inContext { lock.lock(); defer { lock.unlock() }; return try !rows("SELECT id FROM records WHERE owner=? AND collection='finance_sources' AND id=?",[owner(),id]).isEmpty }
    }
    func transactionIdentityOccupancyIDs() throws -> Set<String> {
        try inContext { lock.lock(); defer { lock.unlock() }; return Set(try rows("SELECT id FROM records WHERE owner=? AND collection='finance_transactions' AND id GLOB 'external_tx_*'",[owner()]).compactMap { $0["id"] }) }
    }
    func sourceIdentityOccupancyIDs() throws -> Set<String> {
        try inContext { lock.lock(); defer { lock.unlock() }; return Set(try rows("SELECT id FROM records WHERE owner=? AND collection='finance_sources' AND id GLOB 'external_source_*'",[owner()]).compactMap { $0["id"] }) }
    }
    func externalIdentityReceipt(expected: [String: ConnorJSONValue], requestID: String) throws -> [String: ConnorJSONValue]? {
        guard let prior = try rows("SELECT collection,payload FROM requests WHERE owner=? AND request_id=?",[owner(),requestID]).first else { return nil }; let value = try decode(prior)
        guard prior["collection"] == "finance_sources", AccountLedgerExternalIdentity.isIdentity(collection: "finance_sources",value: value), AccountLedgerContract.text(value,"requestDigest") == AccountLedgerContract.text(expected,"requestDigest") else { throw AccountLedgerError.invalid("同一请求不能改变外部来源绑定内容。") }; try AccountLedgerContract.validate(collection: "finance_sources",value: value); return value
    }
    func insertExternalIdentity(_ value: [String: ConnorJSONValue], requestID: String) throws {
        guard depth > 0, AccountLedgerExternalIdentity.isIdentity(collection: "finance_sources",value: value), AccountLedgerContract.text(value,"revisionId") == AccountLedgerContract.text(value,"identityRevisionId"), value["parentRevisionId"] == nil else { throw AccountLedgerError.invalid("来源绑定须在同一写事务内创建。") }; try validateBinding(); try AccountLedgerContract.validate(collection: "finance_sources",value: value)
        let account = owner(); let id = AccountLedgerContract.text(value,"id"); let revision = AccountLedgerContract.text(value,"revisionId"); let payload = String(decoding: try JSONEncoder().encode(value),as: UTF8.self)
        try execute("INSERT INTO records(owner,collection,id,book_id,revision_id,payload,deleted) VALUES(?,'finance_sources',?,?,?,?,0)",[account,id,AccountLedgerContract.text(value,"bookId"),revision,payload])
        try execute("INSERT INTO revisions(owner,revision_id,collection,id,payload) VALUES(?,?,'finance_sources',?,?)",[account,revision,id,payload])
        try execute("INSERT INTO requests(owner,request_id,collection,id,payload) VALUES(?,?,'finance_sources',?,?)",[account,requestID,id,payload])
        try execute("INSERT INTO outbox(owner,collection,id,revision_id,request_id,deleted) VALUES(?,'finance_sources',?,?,?,0)",[account,id,revision,requestID]); try validateBinding(); changed = true
    }
    public func list(collection: String, bookID: String? = nil) throws -> [[String: ConnorJSONValue]] {
        return try inContext {
            lock.lock(); defer { lock.unlock() }
            return try rows("SELECT payload FROM records WHERE owner=? AND collection=? AND deleted=0" + (bookID == nil ? " ORDER BY id" : " AND book_id=? ORDER BY id"), [owner(), collection] + (bookID.map { [$0] } ?? [])).map(decode)

        }
    }
    public func history(collection: String, id: String) throws -> [[String: ConnorJSONValue]] {
        return try inContext {
            lock.lock(); defer { lock.unlock() }
            return try rows("SELECT payload FROM revisions WHERE owner=? AND collection=? AND id=? ORDER BY rowid", [owner(), collection, id]).map(decode)

        }
    }
    private func checkRevision(collection: String, value: [String: ConnorJSONValue]) throws {
        if let prior = try rows("SELECT collection,id,payload FROM revisions WHERE owner=? AND revision_id=?", [owner(),AccountLedgerContract.text(value,"revisionId")]).first {
            guard prior["collection"] == collection, prior["id"] == AccountLedgerContract.text(value,"id"), try AccountLedgerImportDraft.equal(collection: collection,decode(prior),value) else { throw AccountLedgerError.invalid("修订编号已被其他内容使用。") }
        }
    }
    public func save(collection: String, value: [String: ConnorJSONValue], requestID: String, deleted: Bool = false) throws {
        return try inContext {
            try AccountLedgerContract.validate(collection: collection, value: value)
            guard !requestID.isEmpty, requestID.utf8.count <= 128 else { throw AccountLedgerError.invalid("请求标识无效。") }
            try transaction {
                let account = owner(); let id = AccountLedgerContract.text(value, "id"); let revision = AccountLedgerContract.text(value, "revisionId"); let payload = try json(value)
                if let prior = try rows("SELECT collection,id,payload FROM requests WHERE owner=? AND request_id=?", [account, requestID]).first {
                    guard prior["collection"] == collection, prior["id"] == id, try AccountLedgerImportDraft.equal(collection: collection,decode(prior),value) else { throw AccountLedgerError.invalid("同一请求不能改变内容。") }; return
                }
                guard try rows("SELECT 1 FROM conflicts WHERE owner=? AND collection=? AND id=?", [account, collection, id]).isEmpty else { throw AccountLedgerError.invalid("存在版本冲突，请先核对。") }
                let prior = try rows("SELECT revision_id,deleted FROM records WHERE owner=? AND collection=? AND id=?", [account, collection, id]).first
                guard prior?["deleted"] != "1", (prior?["revision_id"] ?? "") == AccountLedgerContract.text(value, "parentRevisionId") else { throw AccountLedgerError.invalid("记录已变化或删除，请重新核对。") }
                let bookID = AccountLedgerContract.text(value,"bookId")
                if collection != "finance_books", try get(collection: "finance_books",id: bookID) == nil { throw AccountLedgerError.invalid("账本不存在或账号已变化。") }
                let rawBatch = collection == "finance_sources" ? try get(collection: "finance_batches",id: AccountLedgerContract.text(value,"batchId")) : nil
                let reviewRoot = collection == "finance_sources" ? try get(collection: "finance_batches",id: AccountLedgerContract.text(value,"reviewId")) : nil
                let reviewSource = collection == "finance_sources" ? try get(collection: "finance_sources",id: AccountLedgerContract.text(value,"sourceId")) : nil
                try AccountLedgerCSVBatch.checkWrite(collection: collection,value: value,old: get(collection: collection,id: id),deleted: deleted)
                try AccountLedgerCSVWithdrawal.checkWrite(collection: collection,value: value,old: get(collection: collection,id: id))
                try AccountLedgerExternalIdentity.checkWrite(collection: collection,value: value,old: get(collection: collection,id: id))
                try AccountLedgerCSVIdentityPlan.checkWrite(collection: collection,value: value,old: get(collection: collection,id: id))
                try AccountLedgerBudgetAlertNotice.checkGenericWrite(collection: collection,value: value,old: get(collection: collection,id: id)); try AccountLedgerBudgetCarry.checkGenericWrite(collection: collection,value: value,old: get(collection: collection,id: id))
                try AccountLedgerBudget.checkWrite(collection: collection,value: value,old: get(collection: collection,id: id))
                try checkBudgetCarryReferences(collection: collection,value: value,old: get(collection: collection,id: id),deleted: deleted)
                try AccountLedgerSchedule.checkWrite(collection: collection,value: value,old: get(collection: collection,id: id))
                try AccountLedgerScheduleOccurrence.checkWrite(collection: collection,value: value,old: get(collection: collection,id: id))
                if AccountLedgerBudgetAlert.isAlert(collection: collection,value: value), try get(collection: collection,id: id) == nil, try budgetAlertEverExisted(id: id) { throw AccountLedgerError.invalid("旧阈值设置已删除或尚未完整到达，不能隐式重建。") }; try AccountLedgerBudgetAlert.checkWrite(collection: collection,value: value,old: get(collection: collection,id: id)); try AccountLedgerScheduleReminder.checkWrite(collection: collection,value: value,old: get(collection: collection,id: id))
                try AccountLedgerScheduleNotice.checkWrite(collection: collection,value: value,old: get(collection: collection,id: id),deleted: deleted)
                try AccountLedgerSavingsGoal.checkWrite(collection: collection,value: value,old: get(collection: collection,id: id))
                try checkSavingsGoalOccupation(collection: collection,value: value,old: get(collection: collection,id: id),deleted: deleted)
                try AccountLedgerSavingsAllocation.checkGenericWrite(collection: collection,value: value,old: get(collection: collection,id: id))
                if collection == "finance_transactions" { let financeBookID = AccountLedgerContract.text(value,"bookId"); try AccountLedgerCSVWithdrawalAdmission.checkSourceWrite(value,transactions: list(collection: "finance_transactions",bookID: financeBookID),batches: list(collection: "finance_batches",bookID: financeBookID),sources: list(collection: "finance_sources",bookID: financeBookID),conflicts: conflicts(bookID: financeBookID)) }
                try AccountLedgerCSVReview.checkWrite(collection: collection,value: value,old: get(collection: collection,id: id),deleted: deleted,root: reviewRoot,source: reviewSource)
                try AccountLedgerImportDraft.checkWrite(collection: collection,value: value,old: get(collection: collection,id: id),deleted: deleted,batch: rawBatch)
                if ["finance_accounts","finance_transactions"].contains(collection), let book = try get(collection: "finance_books",id: bookID) {
                    try AccountLedgerAdjustment.validateWrite(collection: collection,value: value,old: get(collection: collection,id: id),deleted: deleted,book: book,accounts: list(collection: "finance_accounts",bookID: bookID),transactions: list(collection: "finance_transactions",bookID: bookID),conflicts: projectionConflicts(bookID: bookID))
                }
                if collection == "finance_transactions" { try AccountLedgerBusinessRules.validateOpeningDiscardContext(value,conflicts: conflicts(bookID: AccountLedgerContract.text(value,"bookId"))); try AccountLedgerBusinessRules.validate(value,accounts: list(collection: "finance_accounts",bookID: bookID),transactions: list(collection: "finance_transactions",bookID: bookID)) }
                if collection == "finance_accounts", let old = try get(collection: collection,id: id) { try AccountLedgerBusinessRules.validateAccount(value,old: old,transactions: list(collection: "finance_transactions",bookID: bookID)) }
                if collection == "finance_reports", AccountLedgerContract.text(value,"kind") == "reconciliation" {
                    guard prior == nil, !deleted, let book = try get(collection: "finance_books",id: bookID) else { throw AccountLedgerError.invalid("核对记录作为历史保留，请新建一次核对。") }
                    try AccountLedgerReconciliation.check(value,book: book,accounts: list(collection: "finance_accounts",bookID: bookID),transactions: list(collection: "finance_transactions",bookID: bookID),conflicts: projectionConflicts(bookID: bookID))
                }
                try checkRevision(collection: collection, value: value)
                try execute("INSERT OR IGNORE INTO revisions(owner,revision_id,collection,id,payload) VALUES(?,?,?,?,?)", [account, revision, collection, id, payload])
                try execute("INSERT OR REPLACE INTO records(owner,collection,id,book_id,revision_id,payload,deleted) VALUES(?,?,?,?,?,?,?)", [account, collection, id, AccountLedgerContract.text(value, "bookId"), revision, payload, deleted ? "1" : "0"])
                try execute("INSERT INTO requests(owner,request_id,collection,id,payload) VALUES(?,?,?,?,?)", [account, requestID, collection, id, payload])
                try execute("INSERT OR REPLACE INTO outbox(owner,collection,id,revision_id,request_id,deleted) VALUES(?,?,?,?,?,?)", [account, collection, id, revision, requestID, deleted ? "1" : "0"])
                changed = true
            }

        }
    }
}

extension AccountLedgerStore {
    public struct SyncRecord: Sendable {
        public let collection: String
        public let id: String
        public let value: [String: ConnorJSONValue]
        public let deleted: Bool
        public let revisionID: String
    }
    public func syncRecords() throws -> [SyncRecord] {
        return try inContext {
            lock.lock(); defer { lock.unlock() }
            return try rows("SELECT r.* FROM records r WHERE owner=? AND NOT EXISTS(SELECT 1 FROM conflicts c WHERE c.owner=r.owner AND c.collection=r.collection AND c.id=r.id)", [owner()]).map {
                SyncRecord(collection: $0["collection"]!, id: $0["id"]!, value: try decode($0), deleted: $0["deleted"] == "1", revisionID: $0["revision_id"]!)
            }

        }
    }
    public func conflicts(bookID: String? = nil) throws -> [[String: ConnorJSONValue]] {
        return try inContext {
            lock.lock(); defer { lock.unlock() }
            return try rows("SELECT c.* FROM conflicts c JOIN records r ON c.owner=r.owner AND c.collection=r.collection AND c.id=r.id WHERE c.owner=?" + (bookID == nil ? "" : " AND r.book_id=?"), [owner()] + (bookID.map { [$0] } ?? [])).map {
                ["collection": .string($0["collection"]!), "id": .string($0["id"]!), "version": .number(Double($0["version"]!)!), "deleted": .bool($0["deleted"] == "1"), "remote": .object(try decode($0))]
            }

        }
    }
    public func acknowledge(collection: String, id: String, revisionID: String) throws {
        return try inContext {
            lock.lock(); defer { lock.unlock() }
            try execute("DELETE FROM outbox WHERE owner=? AND collection=? AND id=? AND revision_id=?", [owner(), collection, id, revisionID])

        }
    }
    private func writeRemote(collection: String, value: [String: ConnorJSONValue], deleted: Bool) throws {
        let account = owner(); let id = AccountLedgerContract.text(value, "id"); let revision = AccountLedgerContract.text(value, "revisionId"); let payload = try json(value)
        try checkRevision(collection: collection, value: value)
        try execute("INSERT OR IGNORE INTO revisions(owner,revision_id,collection,id,payload) VALUES(?,?,?,?,?)", [account, revision, collection, id, payload])
        try execute("INSERT OR REPLACE INTO records(owner,collection,id,book_id,revision_id,payload,deleted) VALUES(?,?,?,?,?,?,?)", [account, collection, id, AccountLedgerContract.text(value, "bookId"), revision, payload, deleted ? "1" : "0"])
    }
    @discardableResult public func applyRemote(collection: String, id: String, value: [String: ConnorJSONValue], deleted: Bool, version: Int64) throws -> Bool {
        return try inContext {
            try AccountLedgerContract.validate(collection: collection, value: value)
            guard AccountLedgerContract.text(value, "id") == id else { throw AccountLedgerError.invalid("同步标识与账务内容不一致。") }
            return try transaction {
                let account = owner()
                let arguments = [account, collection, id]
                let local = try rows("SELECT payload,deleted FROM records WHERE owner=? AND collection=? AND id=?", arguments).first
                let dirty = try !rows("SELECT 1 FROM outbox WHERE owner=? AND collection=? AND id=?", arguments).isEmpty
                let conflict = try !rows("SELECT 1 FROM conflicts WHERE owner=? AND collection=? AND id=?", arguments).isEmpty
                if dirty, let local, try AccountLedgerImportDraft.equal(collection: collection,decode(local),value) == false || (local["deleted"] == "1") != deleted {
                    let localValue = try decode(local)
                    if !deleted, AccountLedgerContract.text(localValue, "parentRevisionId") == AccountLedgerContract.text(value, "revisionId") { return false }
                    try execute("INSERT OR REPLACE INTO conflicts(owner,collection,id,version,payload,deleted) VALUES(?,?,?,?,?,?)", arguments + [String(version), try json(value), deleted ? "1" : "0"])
                    changed = true; return false
                }
                if conflict {
                    try execute("UPDATE conflicts SET version=?,payload=?,deleted=? WHERE owner=? AND collection=? AND id=?", [String(version), try json(value), deleted ? "1" : "0"] + arguments)
                    changed = true; return false
                }
                try writeRemote(collection: collection, value: value, deleted: deleted)
                try acknowledge(collection: collection, id: id, revisionID: AccountLedgerContract.text(value, "revisionId"))
                changed = true; return true
            }

        }
    }
    public func resolve(collection: String, id: String, expectedVersion: Int64, keepLocal: Bool, requestID: String) throws {
        return try inContext {
            guard !requestID.isEmpty, requestID.utf8.count <= 128 else { throw AccountLedgerError.invalid("请求标识无效。") }
            try transaction {
                let arguments = [owner(), collection, id]
                guard let conflict = try rows("SELECT * FROM conflicts WHERE owner=? AND collection=? AND id=?", arguments).first,
                      conflict["version"] == String(expectedVersion) else { throw AccountLedgerError.invalid("远端版本已变化，请重新核对。") }
                let deleted = conflict["deleted"] == "1"
                guard !keepLocal || !deleted else { throw AccountLedgerError.invalid("远端已删除，请保留删除并新建记录。") }
                let remote = try decode(conflict)
                guard !keepLocal || !AccountLedgerNoticeSyncGuard.isRecord(collection: collection,id: id) else { throw AccountLedgerError.invalid("提醒投递冲突请采用云端版本，再明确取消或重试。") }
                var value = remote
                if keepLocal {
                    guard let local = try get(collection: collection, id: id) else { throw AccountLedgerError.invalid("本机记录不存在。") }
                    value = local; value["parentRevisionId"] = remote["revisionId"]; value["revisionId"] = .string(UUID().uuidString.lowercased())
                    try AccountLedgerBudgetAlertNotice.checkGenericWrite(collection: collection,value: value,old: remote); try AccountLedgerBudgetCarry.checkGenericWrite(collection: collection,value: value,old: remote)
                    try AccountLedgerBudgetAlert.checkWrite(collection: collection,value: value,old: remote); try AccountLedgerBudget.checkWrite(collection: collection,value: value,old: remote)
                    try checkBudgetCarryReferences(collection: collection,value: value,old: remote,deleted: false)
                    try AccountLedgerSavingsGoal.checkWrite(collection: collection,value: value,old: remote)
                    try checkSavingsGoalOccupation(collection: collection,value: value,old: remote,deleted: false)
                    if AccountLedgerSavingsAllocation.isAllocation(collection: collection,value: value) || AccountLedgerSavingsAllocation.isAllocation(collection: collection,value: remote) { throw AccountLedgerError.invalid("分配清单请采用云端版本，再从实际预览核对。") }
                }
                try AccountLedgerContract.validate(collection: collection, value: value)
                if collection == "finance_transactions" {
                    let book = AccountLedgerContract.text(value,"bookId")
                    try AccountLedgerAdjustment.validateResolution(value,old: get(collection: collection,id: id),deleted: deleted,accounts: list(collection: "finance_accounts",bookID: book),transactions: list(collection: "finance_transactions",bookID: book),conflicts: projectionConflicts(bookID: book))
                }
                if collection == "finance_transactions" { try AccountLedgerBusinessRules.validateOpeningDiscardContext(value,conflicts: conflicts(bookID: AccountLedgerContract.text(value,"bookId"))); if !AccountLedgerCSVWithdrawal.isReversal(value) { try AccountLedgerBusinessRules.validate(value,accounts: list(collection: "finance_accounts",bookID: AccountLedgerContract.text(value,"bookId")),transactions: list(collection: "finance_transactions",bookID: AccountLedgerContract.text(value,"bookId"))) } }
                if deleted, collection == "finance_transactions", try list(collection: "finance_transactions",bookID: AccountLedgerContract.text(value,"bookId")).contains(where: { AccountLedgerContract.text($0,"originalTransactionId") == id && $0["voided"] != .bool(true) }) { throw AccountLedgerError.invalid("请先撤销关联退款，再采用删除版本。") }
                if keepLocal { try writeRemote(collection: collection,value: remote,deleted: deleted) }
                try writeRemote(collection: collection, value: value, deleted: !keepLocal && deleted)
                try execute("DELETE FROM conflicts WHERE owner=? AND collection=? AND id=?", arguments)
                try execute("DELETE FROM outbox WHERE owner=? AND collection=? AND id=?", arguments)
                if keepLocal { try execute("INSERT INTO outbox(owner,collection,id,revision_id,request_id,deleted) VALUES(?,?,?,?,?,0)", arguments + [AccountLedgerContract.text(value, "revisionId"), requestID]) }
                changed = true
            }

        }
    }
}

// Same-file extension retains private SQLite access; callers use the verified service operation.
extension AccountLedgerStore {
    func csvCommitReceipt(bookID: String, reviewID: String, basis: String, requestID: String) throws -> [String: ConnorJSONValue]? {
        guard let prior = try rows("SELECT collection,payload FROM requests WHERE owner=? AND request_id=?",[owner(),requestID]).first else { return nil }
        let root = try decode(prior)
        guard prior["collection"] == "finance_batches", AccountLedgerContract.text(root,"kind") == "csv_commit", root["commitVersion"] == .number(1), AccountLedgerContract.text(root,"bookId") == bookID, AccountLedgerContract.text(root,"reviewId") == reviewID, AccountLedgerContract.text(root,"commitBasis") == basis else { throw AccountLedgerError.invalid("同一请求不能改变入账内容，请使用新的请求标识。") }
        return root
    }
    func insertCSVCommit(_ plan: AccountLedgerCSVBatch.Plan, requestID: String) throws {
        guard depth > 0 else { throw AccountLedgerError.invalid("正式批次须在同一写事务内保存。") }; try validateBinding()
        let account = owner(); let suffix = String(AccountLedgerContract.text(plan.root,"id").dropFirst(13))
        var items: [(String,[String: ConnorJSONValue],String)] = [("finance_batches",plan.root,requestID)]
        items += (plan.members + plan.bindings).map { ("finance_sources",$0,"csv_commit_source_" + suffix + "_" + AccountLedgerContract.text($0,"id")) }
        items += plan.transactions.map { ("finance_transactions",$0,"csv_commit_tx_" + suffix + "_" + AccountLedgerContract.text($0,"id")) }
        var queries: [OpaquePointer] = []; defer { for query in queries { sqlite3_finalize(query) } }
        for sql in ["INSERT INTO records(owner,collection,id,book_id,revision_id,payload,deleted) VALUES(?,?,?,?,?,?,0)","INSERT INTO revisions(owner,revision_id,collection,id,payload) VALUES(?,?,?,?,?)","INSERT INTO requests(owner,request_id,collection,id,payload) VALUES(?,?,?,?,?)","INSERT INTO outbox(owner,collection,id,revision_id,request_id,deleted) VALUES(?,?,?,?,?,0)"] { queries.append(try statement(sql,[])) }
        let transient = unsafeBitCast(-1,to: sqlite3_destructor_type.self)
        for (collection,value,key) in items {
            try AccountLedgerContract.validate(collection: collection,value: value); try AccountLedgerCSVBatch.checkWrite(collection: collection,value: value,old: nil,deleted: false,allowCreation: true)
            guard key.utf16.count <= 128, AccountLedgerContract.text(value,"bookId") == AccountLedgerContract.text(plan.root,"bookId") else { throw AccountLedgerError.invalid("批次请求或所属账本无效。") }
            let id = AccountLedgerContract.text(value,"id"); let revision = AccountLedgerContract.text(value,"revisionId"); let payload = try json(value)
            let arguments = [[account,collection,id,AccountLedgerContract.text(value,"bookId"),revision,payload],[account,revision,collection,id,payload],[account,key,collection,id,payload],[account,collection,id,revision,key]]
            for (index,query) in queries.enumerated() {
                sqlite3_reset(query); sqlite3_clear_bindings(query)
                for (position,argument) in arguments[index].enumerated() { guard sqlite3_bind_text(query,Int32(position + 1),argument,-1,transient) == SQLITE_OK else { throw AccountLedgerError.invalid("批次参数无效，整批入账已回滚。") } }
                guard sqlite3_step(query) == SQLITE_DONE else { throw AccountLedgerError.invalid("批次身份已占用或写入失败，整批入账已回滚。") }
            }
        }
        try validateBinding(); changed = true
    }
    func csvIdentityCommitReceipt(bookID: String,planID: String,basis: String,requestID: String) throws -> [String: ConnorJSONValue]? {
        guard let prior = try rows("SELECT collection,payload FROM requests WHERE owner=? AND request_id=?",[owner(),requestID]).first else { return nil }; let root = try decode(prior)
        guard prior["collection"] == "finance_batches", AccountLedgerContract.text(root,"kind") == "csv_commit", root["commitVersion"] == .number(2), AccountLedgerContract.text(root,"bookId") == bookID, AccountLedgerContract.text(root,"identityPlanId") == planID, AccountLedgerContract.text(root,"commitBasis") == basis else { throw AccountLedgerError.invalid("同一请求不能改变身份入账内容，请使用新的请求标识。") }; try AccountLedgerContract.validate(collection: "finance_batches",value: root); return root
    }
    func insertCSVIdentityCommit(_ plan: AccountLedgerCSVIdentityBatch.Plan, requestID: String) throws {
        guard depth > 0 else { throw AccountLedgerError.invalid("正式批次须在同一写事务内保存。") }; try validateBinding(); try AccountLedgerCSVIdentityBatch.verifyInitial(plan)
        let account = owner(); let suffix = String(AccountLedgerContract.text(plan.root,"id").dropFirst(13))
        var items: [(String,[String: ConnorJSONValue],String)] = [("finance_batches",plan.root,requestID)]
        items += (plan.members + plan.fileBindings).map { ("finance_sources",$0,"csv_commit_source_" + suffix + "_" + AccountLedgerContract.text($0,"id")) }
        var sourceRequests: [String: String] = [:]
        for row in plan.members where AccountLedgerContract.text(row,"identityBindingAction") == "create" { guard case let .object(source)? = row["identityBindingSnapshot"], let index = AccountLedgerImportDraft.integer(row,"rowIndex") else { throw AccountLedgerError.invalid("新增来源请求缺失。") }; sourceRequests[AccountLedgerContract.text(source,"id")] = AccountLedgerCSVIdentityBatch.sourceRequest(AccountLedgerContract.text(plan.root,"creationKey"),index) }
        for source in plan.newIdentityBindings { guard let request = sourceRequests[AccountLedgerContract.text(source,"id")] else { throw AccountLedgerError.invalid("新增来源请求缺失。") }; items.append(("finance_sources",source,request)) }
        items += plan.transactions.map { ("finance_transactions",$0,"csv_commit_tx_" + suffix + "_" + AccountLedgerContract.text($0,"id")) }
        var queries: [OpaquePointer] = []; defer { for query in queries { sqlite3_finalize(query) } }
        for sql in ["INSERT INTO records(owner,collection,id,book_id,revision_id,payload,deleted) VALUES(?,?,?,?,?,?,0)","INSERT INTO revisions(owner,revision_id,collection,id,payload) VALUES(?,?,?,?,?)","INSERT INTO requests(owner,request_id,collection,id,payload) VALUES(?,?,?,?,?)","INSERT INTO outbox(owner,collection,id,revision_id,request_id,deleted) VALUES(?,?,?,?,?,0)"] { queries.append(try statement(sql,[])) }
        let transient = unsafeBitCast(-1,to: sqlite3_destructor_type.self)
        for (collection,value,key) in items {
            try AccountLedgerContract.validate(collection: collection,value: value); try AccountLedgerCSVBatch.checkWrite(collection: collection,value: value,old: nil,deleted: false,allowCreation: true)
            guard key.utf16.count <= 128, AccountLedgerContract.text(value,"bookId") == AccountLedgerContract.text(plan.root,"bookId") else { throw AccountLedgerError.invalid("批次请求或所属账本无效。") }
            let id = AccountLedgerContract.text(value,"id"); let revision = AccountLedgerContract.text(value,"revisionId"); let payload = try json(value)
            let arguments = [[account,collection,id,AccountLedgerContract.text(value,"bookId"),revision,payload],[account,revision,collection,id,payload],[account,key,collection,id,payload],[account,collection,id,revision,key]]
            for (index,query) in queries.enumerated() {
                sqlite3_reset(query); sqlite3_clear_bindings(query)
                for (position,argument) in arguments[index].enumerated() { guard sqlite3_bind_text(query,Int32(position + 1),argument,-1,transient) == SQLITE_OK else { throw AccountLedgerError.invalid("批次参数无效，整批入账已回滚。") } }
                guard sqlite3_step(query) == SQLITE_DONE else { throw AccountLedgerError.invalid("批次身份已占用或写入失败，整批入账已回滚。") }
            }
        }
        try validateBinding(); changed = true
    }
}

extension AccountLedgerStore {
    func csvWithdrawalReceipt(bookID: String, sourceID: String, basis: String, reason: String, requestID: String) throws -> [String: ConnorJSONValue]? {
        guard let prior = try rows("SELECT collection,payload FROM requests WHERE owner=? AND request_id=?",[owner(),requestID]).first else { return nil }
        let root = try decode(prior)
        guard prior["collection"] == "finance_batches", AccountLedgerContract.text(root,"kind") == "csv_withdrawal", AccountLedgerContract.text(root,"bookId") == bookID, AccountLedgerContract.text(root,"sourceBatchId") == sourceID, AccountLedgerContract.text(root,"basis") == basis, Data(AccountLedgerContract.text(root,"reason").utf8) == Data(reason.utf8) else { throw AccountLedgerError.invalid("同一请求不能改变撤回内容，请使用新的请求标识。") }
        return root
    }
    func insertCSVWithdrawal(_ plan: AccountLedgerCSVWithdrawal.Plan, requestID: String) throws {
        guard depth > 0 else { throw AccountLedgerError.invalid("冲销组须在同一写事务内保存。") }; try validateBinding()
        let account = owner(); let suffix = String(AccountLedgerContract.text(plan.root,"id").dropFirst(15))
        var items: [(String,[String: ConnorJSONValue],String)] = [("finance_batches",plan.root,requestID)]
        items += (plan.members + plan.bindings).map { ("finance_sources",$0,"withdraw_source_" + suffix + "_" + AccountLedgerContract.text($0,"id")) }
        items += plan.transactions.map { ("finance_transactions",$0,"withdraw_tx_" + suffix + "_" + AccountLedgerContract.text($0,"id")) }
        var queries: [OpaquePointer] = []; defer { for query in queries { sqlite3_finalize(query) } }
        for sql in ["INSERT INTO records(owner,collection,id,book_id,revision_id,payload,deleted) VALUES(?,?,?,?,?,?,0)","INSERT INTO revisions(owner,revision_id,collection,id,payload) VALUES(?,?,?,?,?)","INSERT INTO requests(owner,request_id,collection,id,payload) VALUES(?,?,?,?,?)","INSERT INTO outbox(owner,collection,id,revision_id,request_id,deleted) VALUES(?,?,?,?,?,0)"] { queries.append(try statement(sql,[])) }
        let transient = unsafeBitCast(-1,to: sqlite3_destructor_type.self)
        for (collection,value,key) in items {
            try AccountLedgerContract.validate(collection: collection,value: value); try AccountLedgerCSVWithdrawal.validate(collection: collection,value: value)
            guard key.utf16.count <= 128, AccountLedgerContract.text(value,"bookId") == AccountLedgerContract.text(plan.root,"bookId") else { throw AccountLedgerError.invalid("撤回请求或所属账本无效。") }
            let id = AccountLedgerContract.text(value,"id"); let revision = AccountLedgerContract.text(value,"revisionId"); let payload = try json(value)
            let arguments = [[account,collection,id,AccountLedgerContract.text(value,"bookId"),revision,payload],[account,revision,collection,id,payload],[account,key,collection,id,payload],[account,collection,id,revision,key]]
            for (index,query) in queries.enumerated() {
                sqlite3_reset(query); sqlite3_clear_bindings(query)
                for (position,argument) in arguments[index].enumerated() { guard sqlite3_bind_text(query,Int32(position + 1),argument,-1,transient) == SQLITE_OK else { throw AccountLedgerError.invalid("批次参数无效，整批撤回已回滚。") } }
                guard sqlite3_step(query) == SQLITE_DONE else { throw AccountLedgerError.invalid("批次身份已占用或写入失败，整批撤回已回滚。") }
            }
        }
        try validateBinding(); changed = true
    }
}

extension AccountLedgerStore {
    func csvWithdrawalStateReceipt(bookID: String, id: String, active: Bool, expectedRevisionID: String, basis: String, reason: String, requestID: String) throws -> [String: ConnorJSONValue]? {
        guard let prior = try rows("SELECT collection,payload FROM requests WHERE owner=? AND request_id=?",[owner(),requestID]).first else { return nil }; let root = try decode(prior)
        guard prior["collection"] == "finance_batches", AccountLedgerContract.text(root,"kind") == "csv_withdrawal", AccountLedgerContract.text(root,"bookId") == bookID, AccountLedgerContract.text(root,"id") == id, AccountLedgerContract.text(root,"state") == (active ? "active" : "cancelled"), AccountLedgerContract.text(root,"stateBasisRevisionId") == expectedRevisionID, AccountLedgerContract.text(root,"stateBasis") == basis, Data(AccountLedgerContract.text(root,"stateReason").utf8) == Data(reason.utf8) else { throw AccountLedgerError.invalid("同一请求不能改变撤回状态内容，请使用新的请求标识。") }; return root
    }
    func updateCSVWithdrawalState(_ value: [String: ConnorJSONValue], expectedRevisionID: String, requestID: String) throws {
        guard depth > 0 else { throw AccountLedgerError.invalid("撤回状态须在同一写事务内保存。") }; try validateBinding(); try AccountLedgerContract.validate(collection: "finance_batches",value: value)
        let account = owner(); let id = AccountLedgerContract.text(value,"id"); let revision = AccountLedgerContract.text(value,"revisionId"); let payload = try json(value)
        try execute("UPDATE records SET revision_id=?,payload=? WHERE owner=? AND collection='finance_batches' AND id=? AND deleted=0 AND revision_id=?",[revision,payload,account,id,expectedRevisionID])
        try execute("INSERT INTO revisions(owner,revision_id,collection,id,payload) VALUES(?,?,'finance_batches',?,?)",[account,revision,id,payload])
        try execute("INSERT INTO requests(owner,request_id,collection,id,payload) VALUES(?,?,'finance_batches',?,?)",[account,requestID,id,payload])
        try execute("INSERT OR REPLACE INTO outbox(owner,collection,id,revision_id,request_id,deleted) VALUES(?,'finance_batches',?,?,?,0)",[account,id,revision,requestID])
        guard let current = try get(collection: "finance_batches",id: id), AccountLedgerContract.text(current,"revisionId") == revision else { throw AccountLedgerError.invalid("撤回状态未被采用，操作已回滚。") }; try validateBinding(); changed = true
    }
}


extension AccountLedgerStore {
    func csvIdentityPlanReceipt(digest: String, requestID: String) throws -> [String: ConnorJSONValue]? {
        guard let previous = try rows("SELECT collection,payload FROM requests WHERE owner=? AND request_id=?",[owner(),requestID]).first else { return nil }; let value = try decode(previous)
        guard previous["collection"] == "finance_batches", AccountLedgerContract.text(value,"kind") == "csv_identity_plan", AccountLedgerContract.text(value,"requestDigest") == digest else { throw AccountLedgerError.invalid("同一请求不能改变身份计划内容，请使用新的请求标识。") }; try AccountLedgerContract.validate(collection: "finance_batches",value: value); return value
    }
    func insertCSVIdentityPlan(_ plan: AccountLedgerCSVIdentityPlan.Plan, requestID: String) throws {
        guard depth > 0 else { throw AccountLedgerError.invalid("身份计划须在同一写事务内保存。") }; try validateBinding(); try AccountLedgerCSVIdentityPlan.verify(plan)
        guard AccountLedgerContract.text(plan.root,"revisionId") == AccountLedgerContract.text(plan.root,"identityPlanRevisionId"), plan.root["parentRevisionId"] == nil, plan.members.allSatisfy({ AccountLedgerContract.text($0,"revisionId") == AccountLedgerContract.text($0,"identityPlanRowRevisionId") && $0["parentRevisionId"] == nil }) else { throw AccountLedgerError.invalid("身份计划只能创建初始快照。") }
        let account = owner(); let suffix = String(AccountLedgerContract.text(plan.root,"creationKey").prefix(24)); var items: [(String,[String: ConnorJSONValue],String)] = [("finance_batches",plan.root,requestID)]
        items += plan.members.map { ("finance_sources",$0,"identity_plan_row_" + suffix + "_" + String(AccountLedgerImportDraft.integer($0,"rowIndex")!)) }
        var queries: [OpaquePointer] = []; defer { for query in queries { sqlite3_finalize(query) } }
        for sql in ["INSERT INTO records(owner,collection,id,book_id,revision_id,payload,deleted) VALUES(?,?,?,?,?,?,0)","INSERT INTO revisions(owner,revision_id,collection,id,payload) VALUES(?,?,?,?,?)","INSERT INTO requests(owner,request_id,collection,id,payload) VALUES(?,?,?,?,?)","INSERT INTO outbox(owner,collection,id,revision_id,request_id,deleted) VALUES(?,?,?,?,?,0)"] { queries.append(try statement(sql,[])) }
        let transient = unsafeBitCast(-1,to: sqlite3_destructor_type.self)
        for (collection,value,key) in items {
            guard !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, key.utf16.count <= 128 else { throw AccountLedgerError.invalid("身份计划请求无效。") }; let id = AccountLedgerContract.text(value,"id"); let revision = AccountLedgerContract.text(value,"revisionId"); let payload = try json(value)
            let arguments = [[account,collection,id,AccountLedgerContract.text(value,"bookId"),revision,payload],[account,revision,collection,id,payload],[account,key,collection,id,payload],[account,collection,id,revision,key]]
            for (index,query) in queries.enumerated() { sqlite3_reset(query); sqlite3_clear_bindings(query); for (position,argument) in arguments[index].enumerated() { guard sqlite3_bind_text(query,Int32(position + 1),argument,-1,transient) == SQLITE_OK else { throw AccountLedgerError.invalid("身份计划参数无效，已整批回滚。") } }; guard sqlite3_step(query) == SQLITE_DONE else { throw AccountLedgerError.invalid("身份计划资料已占用或写入失败，已整批回滚。") } }
        }
        try validateBinding(); changed = true
    }
}

// Same-file access keeps budget receipts in the ordinary request history.
extension AccountLedgerStore {
    func dialogueReceipt(requestID: String) throws -> [String: ConnorJSONValue]? {
        try inContext {
            guard let row = try rows("SELECT collection,payload FROM requests WHERE owner=? AND request_id=?",[owner(),requestID]).first else { return nil }
            guard let collection = row["collection"],["finance_plans","finance_transactions"].contains(collection)
            else { throw AccountLedgerError.invalid("请求已用于其他操作。") }
            let value = try decode(row)
            try AccountLedgerContract.validate(collection: collection,value: value)
            return value
        }
    }

    func budgetReceipt(requestID: String) throws -> [String: ConnorJSONValue]? {
        guard let row = try rows("SELECT collection,payload FROM requests WHERE owner=? AND request_id=?",[owner(),requestID]).first else { return nil }; let value = try decode(row)
        guard row["collection"] == "finance_plans", AccountLedgerBudget.isBudget(collection: "finance_plans",value: value) else { throw AccountLedgerError.invalid("同一请求已用于其他操作。") }; try AccountLedgerBudget.validate(collection: "finance_plans",value: value); return value
    }
}

extension AccountLedgerStore {
    func goalReceipt(requestID: String) throws -> [String: ConnorJSONValue]? {
        guard let row = try rows("SELECT collection,payload FROM requests WHERE owner=? AND request_id=?",[owner(),requestID]).first else { return nil }; let value = try decode(row)
        guard row["collection"] == "finance_plans", AccountLedgerSavingsGoal.isGoal(collection: "finance_plans",value: value) else { throw AccountLedgerError.invalid("同一请求已用于其他操作。") }; try AccountLedgerContract.validate(collection: "finance_plans",value: value); return value
    }
    func noticeReceipt(requestID: String) throws -> [String: ConnorJSONValue]? {
        guard let row = try rows("SELECT collection,payload FROM requests WHERE owner=? AND request_id=?",[owner(),requestID]).first else { return nil }; let value = try decode(row)
        guard row["collection"] == "finance_plans", AccountLedgerScheduleNotice.isNotice(collection: "finance_plans",value: value) else { throw AccountLedgerError.invalid("同一请求已用于其他操作。") }; try AccountLedgerContract.validate(collection: "finance_plans",value: value); return value
    }
    func reminderReceipt(requestID: String) throws -> [String: ConnorJSONValue]? {
        guard let row = try rows("SELECT collection,payload FROM requests WHERE owner=? AND request_id=?",[owner(),requestID]).first else { return nil }; let value = try decode(row)
        guard row["collection"] == "finance_plans", AccountLedgerScheduleReminder.isReminder(collection: "finance_plans",value: value) else { throw AccountLedgerError.invalid("同一请求已用于其他操作。") }; try AccountLedgerScheduleReminder.validate(collection: "finance_plans",value: value); return value
    }
    func occurrenceReceipt(requestID: String) throws -> [String: ConnorJSONValue]? {
        guard let row = try rows("SELECT collection,payload FROM requests WHERE owner=? AND request_id=?",[owner(),requestID]).first else { return nil }; let value = try decode(row)
        guard row["collection"] == "finance_plans", AccountLedgerScheduleOccurrence.isOccurrence(collection: "finance_plans",value: value) else { throw AccountLedgerError.invalid("同一请求已用于其他操作。") }; try AccountLedgerScheduleOccurrence.validate(collection: "finance_plans",value: value); return value
    }
    func scheduleReceipt(requestID: String) throws -> [String: ConnorJSONValue]? {
        guard let row = try rows("SELECT collection,payload FROM requests WHERE owner=? AND request_id=?",[owner(),requestID]).first else { return nil }; let value = try decode(row)
        guard row["collection"] == "finance_plans", AccountLedgerSchedule.isSchedule(collection: "finance_plans",value: value) else { throw AccountLedgerError.invalid("同一请求已用于其他操作。") }; try AccountLedgerSchedule.validate(collection: "finance_plans",value: value); return value
    }
}

extension AccountLedgerStore {
    public func hasPendingLedgerSync() throws -> Bool { try inContext { try !rows("SELECT 1 FROM outbox WHERE owner=? LIMIT 1",[owner()]).isEmpty } }
    func noticeIdentityEverExisted(id: String) throws -> Bool { try inContext { try !rows("SELECT 1 FROM records WHERE owner=? AND collection='finance_plans' AND id=? UNION SELECT 1 FROM revisions WHERE owner=? AND collection='finance_plans' AND id=? LIMIT 1",[owner(),id,owner(),id]).isEmpty } }
}

// Same-file access keeps verified allocation commits inside the ordinary SQLite transaction.
extension AccountLedgerStore {
    private typealias AllocationRecord = [String: ConnorJSONValue]
    private func allocationText(_ value: AllocationRecord?,_ key: String) -> String { AccountLedgerContract.text(value ?? [:],key) }
    private func allocationConflicts(bookID: String) throws -> [AllocationRecord] { var result = try conflicts(bookID: bookID); for c in try conflicts() { if case let .object(remote)? = c["remote"],AccountLedgerSavingsAllocation.isAllocation(collection: allocationText(c,"collection"),value: remote),!result.contains(where: { allocationText($0,"collection") == allocationText(c,"collection") && allocationText($0,"id") == allocationText(c,"id") }) { result.append(c) } }; return result }
    private func allocationSnapshot(bookID: String,accountID: String) throws -> AccountLedgerSavingsAllocationProjection.Snapshot {
        guard let book = try get(collection: "finance_books",id: bookID),let zone = TimeZone(identifier: allocationText(book,"timeZone")) else { throw AccountLedgerError.invalid("账本或时区不存在。") }
        let formatter = DateFormatter(); formatter.calendar = Calendar(identifier: .gregorian); formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.timeZone = zone; formatter.dateFormat = "yyyy-MM-dd"; let today = formatter.string(from: Date()); let id = "allocation_" + (try AccountLedgerSavingsAllocation.key(book: bookID,account: accountID)).prefix(24)
        let existed = try !rows("SELECT 1 FROM records WHERE owner=? AND collection='finance_plans' AND id=? UNION SELECT 1 FROM revisions WHERE owner=? AND collection='finance_plans' AND id=? LIMIT 1",[owner(),id,owner(),id]).isEmpty
        return try AccountLedgerSavingsAllocationProjection.Snapshot(book: book,accounts: list(collection: "finance_accounts",bookID: bookID),transactions: list(collection: "finance_transactions",bookID: bookID),plans: list(collection: "finance_plans").filter { allocationText($0,"bookId") == bookID || AccountLedgerSavingsAllocation.isAllocation(collection: "finance_plans",value: $0) },reports: list(collection: "finance_reports",bookID: bookID),sources: list(collection: "finance_sources",bookID: bookID),batches: list(collection: "finance_batches",bookID: bookID),conflicts: allocationConflicts(bookID: bookID),facts: projectionConflicts(bookID: bookID),today: today,context: contextStamp,everExisted: existed)
    }
    func readSavingsAllocation(bookID: String,accountID: String) throws -> [String: ConnorJSONValue] { try inContext { try transaction { let result = try AccountLedgerSavingsAllocationProjection.overview(allocationSnapshot(bookID: bookID,accountID: accountID),account: accountID); try validateBinding(); return result } } }
    func previewSavingsAllocation(bookID: String,accountID: String,action: String,reportID: String,reportRevisionID: String,members: [[String: ConnorJSONValue]],reason: String) throws -> [String: ConnorJSONValue] { try inContext { try transaction { let result = try AccountLedgerSavingsAllocationProjection.preview(allocationSnapshot(bookID: bookID,accountID: accountID),account: accountID,action: action,reportID: reportID,reportRevision: reportRevisionID,members: members,reason: reason); try validateBinding(); return result } } }
    func commitSavingsAllocation(bookID: String,accountID: String,action: String,reportID: String,reportRevisionID: String,members: [[String: ConnorJSONValue]],reason: String,expectedRevisionID: String,basis: String,requestID: String) throws -> [String: ConnorJSONValue] {
        guard !requestID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,requestID.utf16.count <= 128,!requestID.contains("\0") else { throw AccountLedgerError.invalid("缺少稳定分配请求。") }; let sorted = members.sorted { allocationText($0,"goalId") < allocationText($1,"goalId") }
        return try inContext { try transaction {
            let id = "allocation_" + (try AccountLedgerSavingsAllocation.key(book: bookID,account: accountID)).prefix(24)
            if let row = try rows("SELECT collection,payload FROM requests WHERE owner=? AND request_id=?",[owner(),requestID]).first {
                let prior = try decode(row); guard row["collection"] == "finance_plans",AccountLedgerSavingsAllocation.isAllocation(collection: "finance_plans",value: prior),allocationText(prior,"id") == id,allocationText(prior,"bookId") == bookID,allocationText(prior,"action") == action,allocationText(prior,"parentRevisionId") == expectedRevisionID,allocationText(prior,"basis") == basis,allocationText(prior,"reason").utf8.elementsEqual(reason.utf8),allocationText(prior,"reconciliationId") == reportID,allocationText(prior,"reconciliationRevisionId") == reportRevisionID,prior["members"] == .array(sorted.map(ConnorJSONValue.object)) else { throw AccountLedgerError.invalid("同一请求不能改变分配或释放内容。") }; try AccountLedgerContract.validate(collection: "finance_plans",value: prior); try validateBinding(); return prior
            }
            let snapshot = try allocationSnapshot(bookID: bookID,accountID: accountID); let old = try get(collection: "finance_plans",id: id); guard allocationText(old,"revisionId") == expectedRevisionID else { throw AccountLedgerError.invalid("分配清单已变化，请重新预览。") }
            let preview = try AccountLedgerSavingsAllocationProjection.preview(snapshot,account: accountID,action: action,reportID: reportID,reportRevision: reportRevisionID,members: sorted,reason: reason); guard preview["canSubmit"] == .bool(true),allocationText(preview,"basis") == basis else { throw AccountLedgerError.invalid("对账、目标或分配依据已变化，请重新预览。") }
            let f = DateFormatter(); f.calendar = Calendar(identifier: .gregorian); f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = TimeZone(secondsFromGMT: 0); f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss.SSS'Z'"; let time = f.string(from: Date()); let value: AllocationRecord
            if action == "release" { guard let old else { throw AccountLedgerError.invalid("原分配清单不存在。") }; value = try AccountLedgerSavingsAllocation.buildRelease(old: old,members: sorted,basis: basis,reason: reason,requestID: requestID,recordedAt: time) }
            else { guard let report = snapshot.reports.first(where: { allocationText($0,"id") == reportID }) else { throw AccountLedgerError.invalid("对账观察不存在。") }; value = try AccountLedgerSavingsAllocation.buildSet(book: bookID,account: accountID,currency: allocationText(snapshot.book,"currency"),report: report,members: sorted,basis: basis,reason: reason,requestID: requestID,recordedAt: time,old: old) }
            try validateBinding(); try writeRemote(collection: "finance_plans",value: value,deleted: false); try execute("INSERT INTO requests(owner,request_id,collection,id,payload) VALUES(?,?,'finance_plans',?,?)",[owner(),requestID,id,try json(value)]); try execute("INSERT OR REPLACE INTO outbox(owner,collection,id,revision_id,request_id,deleted) VALUES(?,'finance_plans',?,?,?,0)",[owner(),id,allocationText(value,"revisionId"),requestID]); try validateBinding(); changed = true; return value
        } }
    }
    private func checkSavingsGoalOccupation(collection: String,value: AllocationRecord,old: AllocationRecord?,deleted: Bool) throws {
        guard AccountLedgerSavingsGoal.isGoal(collection: collection,value: old),let old else { return }; if !deleted,allocationText(value,"status") != "ended",try AccountLedgerContract.minor(allocationText(value,"targetMinor")) >= AccountLedgerContract.minor(allocationText(old,"targetMinor")) { return }
        let goal = allocationText(old,"id"); let remote = try conflicts().filter { allocationText($0,"collection") == "finance_plans" }.compactMap { c -> AllocationRecord? in if case let .object(value)? = c["remote"] { return value }; return nil }; let candidates = try list(collection: "finance_plans") + remote
        for p in candidates where AccountLedgerSavingsAllocation.isAllocation(collection: "finance_plans",value: p) { guard case let .array(members)? = p["members"] else { throw AccountLedgerError.invalid("分配依据缺失。") }; for member in members { guard case let .object(m) = member else { throw AccountLedgerError.invalid("分配依据无效。") }; if allocationText(m,"goalId") == goal,try AccountLedgerContract.minor(allocationText(m,"amountMinor")) > 0 { throw AccountLedgerError.invalid("目标仍有已记录或争议额度，请明确释放后再降低、结束或删除。") } } }
    }
}


// Same-file access preserves the ordinary SQLite transaction and its account/session binding.
extension AccountLedgerStore {
    private typealias CarryRecord = [String: ConnorJSONValue]
    private func carryText(_ v: CarryRecord?,_ k: String) -> String { AccountLedgerContract.text(v ?? [:],k) }
    private func carryConflicts(bookID: String) throws -> [CarryRecord] { var result = try conflicts(bookID: bookID); for c in try conflicts() { if case let .object(remote)? = c["remote"], AccountLedgerBudgetCarry.isCarry(collection: carryText(c,"collection"),value: remote), !result.contains(where: { carryText($0,"collection") == carryText(c,"collection") && carryText($0,"id") == carryText(c,"id") }) { result.append(c) } }; return result }
    private func carrySnapshot(bookID: String,targetID: String) throws -> AccountLedgerBudgetCarryProjection.Snapshot {
        guard let book = try get(collection: "finance_books",id: bookID), let zone = TimeZone(identifier: carryText(book,"timeZone")) else { throw AccountLedgerError.invalid("账本或时区不存在。") }; let formatter = DateFormatter(); formatter.calendar = Calendar(identifier: .gregorian); formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.timeZone = zone; formatter.dateFormat = "yyyy-MM-dd"; let today = formatter.string(from: Date()); let id = "carry_" + String(try AccountLedgerBudgetCarry.key(book: bookID,target: targetID).prefix(24)); let existed = try !rows("SELECT 1 FROM records WHERE owner=? AND collection='finance_plans' AND id=? UNION SELECT 1 FROM revisions WHERE owner=? AND collection='finance_plans' AND id=? LIMIT 1",[owner(),id,owner(),id]).isEmpty
        return try .init(book: book,accounts: list(collection: "finance_accounts",bookID: bookID),transactions: list(collection: "finance_transactions",bookID: bookID),plans: list(collection: "finance_plans").filter { carryText($0,"bookId") == bookID || AccountLedgerBudgetCarry.isCarry(collection: "finance_plans",value: $0) },batches: list(collection: "finance_batches",bookID: bookID),sources: list(collection: "finance_sources",bookID: bookID),conflicts: carryConflicts(bookID: bookID),today: today,context: contextStamp,everExisted: existed)
    }
    func readBudgetCarry(bookID: String,targetID: String,offset: Int,limit: Int) throws -> [String: ConnorJSONValue] { try inContext { try transaction { let result = try AccountLedgerBudgetCarryProjection.overview(carrySnapshot(bookID: bookID,targetID: targetID),target: targetID,offset: offset,limit: limit); try validateBinding(); return result } } }
    func previewBudgetCarry(bookID: String,targetID: String,action: String,sourceID: String,sourceRevisionID: String,targetRevisionID: String,reason: String,offset: Int,limit: Int) throws -> [String: ConnorJSONValue] { try inContext { try transaction { let result = try AccountLedgerBudgetCarryProjection.preview(carrySnapshot(bookID: bookID,targetID: targetID),target: targetID,action: action,source: sourceID,sourceRevision: sourceRevisionID,targetRevision: targetRevisionID,reason: reason,offset: offset,limit: limit); try validateBinding(); return result } } }
    func commitBudgetCarry(bookID: String,targetID: String,action: String,sourceID: String,sourceRevisionID: String,targetRevisionID: String,reason: String,expectedRevisionID: String,basis: String,requestID: String) throws -> [String: ConnorJSONValue] {
        guard !requestID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, requestID.utf16.count <= 128, !requestID.contains("\0"), ["set","disable"].contains(action) else { throw AccountLedgerError.invalid("缺少稳定结转请求或明确动作。") }
        return try inContext { try transaction {
            let id = "carry_" + String(try AccountLedgerBudgetCarry.key(book: bookID,target: targetID).prefix(24))
            if let row = try rows("SELECT collection,payload FROM requests WHERE owner=? AND request_id=?",[owner(),requestID]).first {
                let prior = try decode(row); guard row["collection"] == "finance_plans", AccountLedgerBudgetCarry.isCarry(collection: "finance_plans",value: prior), carryText(prior,"id") == id, carryText(prior,"bookId") == bookID, prior["enabled"] == .bool(action == "set"), carryText(prior,"parentRevisionId") == expectedRevisionID, carryText(prior,"basis") == basis, carryText(prior,"reason").utf8.elementsEqual(reason.utf8), carryText(prior,"sourceBudgetId") == sourceID, carryText(prior,"sourceBudgetRevisionId") == sourceRevisionID, carryText(prior,"targetBudgetId") == targetID, carryText(prior,"targetBudgetRevisionId") == targetRevisionID else { throw AccountLedgerError.invalid("同一请求不能改变结转内容。") }; try AccountLedgerContract.validate(collection: "finance_plans",value: prior); try validateBinding(); return prior
            }
            let snapshot = try carrySnapshot(bookID: bookID,targetID: targetID); let old = try get(collection: "finance_plans",id: id); guard carryText(old,"revisionId") == expectedRevisionID else { throw AccountLedgerError.invalid("结转关系已变化，请重新预览。") }; let preview = try AccountLedgerBudgetCarryProjection.preview(snapshot,target: targetID,action: action,source: sourceID,sourceRevision: sourceRevisionID,targetRevision: targetRevisionID,reason: reason); guard preview["canSubmit"] == .bool(true), carryText(preview,"basis") == basis else { throw AccountLedgerError.invalid("预算、实际费用或结转依据已变化，请重新预览。") }
            let f = DateFormatter(); f.calendar = Calendar(identifier: .gregorian); f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = TimeZone(secondsFromGMT: 0); f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss.SSS'Z'"; let time = f.string(from: Date()); let value: CarryRecord
            if action == "disable" { guard let old else { throw AccountLedgerError.invalid("原结转关系不存在。") }; value = try AccountLedgerBudgetCarry.buildDisable(old: old,basis: basis,reason: reason,request: requestID,recordedAt: time) }
            else { value = try AccountLedgerBudgetCarry.buildSet(book: bookID,source: sourceID,sourceRevision: sourceRevisionID,target: targetID,targetRevision: targetRevisionID,currency: carryText(snapshot.book,"currency"),basis: basis,reason: reason,request: requestID,recordedAt: time,old: old) }
            try AccountLedgerContract.validate(collection: "finance_plans",value: value); try AccountLedgerBudgetCarry.checkTransition(value: value,old: old); try validateBinding(); try writeRemote(collection: "finance_plans",value: value,deleted: false); try execute("INSERT INTO requests(owner,request_id,collection,id,payload) VALUES(?,?,'finance_plans',?,?)",[owner(),requestID,id,try json(value)]); try execute("INSERT OR REPLACE INTO outbox(owner,collection,id,revision_id,request_id,deleted) VALUES(?,'finance_plans',?,?,?,0)",[owner(),id,carryText(value,"revisionId"),requestID]); try validateBinding(); changed = true; return value
        } }
    }
    func readBudgetCarryRelations(bookID: String,includeDisabled: Bool,offset: Int,limit: Int) throws -> [String: ConnorJSONValue] { try inContext { try transaction {
        guard (0...100000).contains(offset), (1...200).contains(limit), try get(collection: "finance_books",id: bookID) != nil else { throw AccountLedgerError.invalid("账本或结转分页无效。") }; var records = try list(collection: "finance_plans",bookID: bookID).filter { AccountLedgerBudgetCarry.isCarry(collection: "finance_plans",value: $0) }; for row in records { try AccountLedgerBudgetCarry.validate(collection: "finance_plans",value: row) }; records = records.filter { includeDisabled || $0["enabled"] == .bool(true) }; records.sort { carryText($0,"targetBudgetId") == carryText($1,"targetBudgetId") ? carryText($0,"id") < carryText($1,"id") : carryText($0,"targetBudgetId") < carryText($1,"targetBudgetId") }; try validateBinding(); return ["state": .string("budget_carry_relations"),"bookId": .string(bookID),"totalCount": .number(Double(records.count)),"offset": .number(Double(offset)),"limit": .number(Double(limit)),"hasMore": .bool(offset + limit < records.count),"rows": .array(records.dropFirst(offset).prefix(limit).map(ConnorJSONValue.object)),"postedTransactionCount": .number(0)]
    } } }
    func readBudgetCarryHistory(bookID: String,targetID: String,offset: Int,limit: Int) throws -> [String: ConnorJSONValue] { try inContext { try transaction {
        guard (0...100000).contains(offset), (1...200).contains(limit), try get(collection: "finance_books",id: bookID) != nil else { throw AccountLedgerError.invalid("账本或结转历史分页无效。") }; let id = "carry_" + String(try AccountLedgerBudgetCarry.key(book: bookID,target: targetID).prefix(24)); let records = try rows("SELECT payload FROM revisions WHERE owner=? AND collection='finance_plans' AND id=? ORDER BY rowid DESC",[owner(),id]).map(decode); try validateBinding(); return ["state": .string("budget_carry_history"),"bookId": .string(bookID),"targetBudgetId": .string(targetID),"carryId": .string(id),"totalCount": .number(Double(records.count)),"offset": .number(Double(offset)),"limit": .number(Double(limit)),"hasMore": .bool(offset + limit < records.count),"rows": .array(records.dropFirst(offset).prefix(limit).map(ConnorJSONValue.object))]
    } } }
    private func checkBudgetCarryReferences(collection: String,value: CarryRecord,old: CarryRecord?,deleted: Bool) throws { guard AccountLedgerBudget.isBudget(collection: collection,value: old) else { return }; try AccountLedgerBudgetCarryProjection.protectBudgetMutation(collection: collection,value: value,old: old,deleted: deleted,plans: list(collection: "finance_plans"),conflicts: conflicts()) }
    func budgetPreviewWithCarry(bookID: String,id: String,offset: Int,limit: Int) throws -> [String: ConnorJSONValue] {
        return try inContext {
        let p = try readBudgetCarry(bookID: bookID,targetID: id,offset: offset,limit: limit); guard case var .object(value)? = p["actual"] else { throw AccountLedgerError.invalid("找不到当前账本的预算。") }; for key in ["calculationAvailable","recordedAmountsComplete","sourceCoverage","usedMinor","remainingMinor","overspentMinor","usageBasisPoints","blockingReasons","baseLimitMinor","carryInMinor","effectiveLimitMinor","recordedUsedMinor"] { value[key] = p[key] ?? .null }; value["limitMinor"] = p["effectiveLimitMinor"] ?? .null; try validateBinding(); return value
        }
    }
}

extension AccountLedgerStore {
    func budgetAlertEverExisted(id: String) throws -> Bool { try inContext { try !rows("SELECT 1 FROM records WHERE owner=? AND collection='finance_plans' AND id=? UNION SELECT 1 FROM revisions WHERE owner=? AND collection='finance_plans' AND id=? LIMIT 1",[owner(),id,owner(),id]).isEmpty } }
    func budgetAlertReceipt(requestID: String) throws -> [String: ConnorJSONValue]? { try inContext {
        guard let row = try rows("SELECT collection,payload FROM requests WHERE owner=? AND request_id=?",[owner(),requestID]).first else { return nil }; let value = try decode(row); guard row["collection"] == "finance_plans", AccountLedgerBudgetAlert.isAlert(collection: "finance_plans",value: value) else { throw AccountLedgerError.invalid("同一请求已用于其他操作。") }; try AccountLedgerBudgetAlert.validate(collection: "finance_plans",value: value); return value
    } }
}

extension AccountLedgerStore {
    func readBudgetAlertObservation(bookID: String,budgetID: String,deviceID: String) throws -> [String: ConnorJSONValue] { try inContext { try transaction {
        let history = try rows("SELECT payload FROM records WHERE owner=? AND collection='finance_plans' AND id GLOB 'alertnotice_*' UNION SELECT payload FROM revisions WHERE owner=? AND collection='finance_plans' AND id GLOB 'alertnotice_*'",[owner(),owner()]).map { try decode($0) }.filter { AccountLedgerContract.text($0,"bookId") == bookID && AccountLedgerContract.text($0,"budgetId") == budgetID }
        let result = try AccountLedgerBudgetAlertProjection.observe(carrySnapshot(bookID: bookID,targetID: budgetID),budget: budgetID,localDevice: deviceID,history: history); try validateBinding(); return result
    } } }
}

extension AccountLedgerStore {
    func registerBudgetAlertClaim(_ row: [String: ConnorJSONValue],ownerID: String,context: String,deviceID: String) throws {
        try validateBinding(); guard depth > 0,owner() == ownerID,contextStamp == context else { throw AccountLedgerError.invalid("预算提醒归属或普通事务已变化。") }; budgetAlertClaims[AccountLedgerContract.text(row,"id")] = AccountLedgerBudgetAlertClaim(row,owner: ownerID,context: context,device: deviceID)
    }
    func takeBudgetAlertClaims(ownerID: String,context: String,deviceID: String) throws -> [AccountLedgerBudgetAlertClaim] {
        try validateBinding(); guard depth > 0 else { throw AccountLedgerError.invalid("预算提醒需要普通事务。") }
        for claim in Array(budgetAlertClaims.values) where !claim.fresh || claim.owner != ownerID || claim.context != context || claim.device != deviceID { budgetAlertClaims.removeValue(forKey: claim.noticeID) }
        guard let next = budgetAlertClaims.values.sorted(by: { $0.noticeID < $1.noticeID }).first else { return [] }; budgetAlertClaims.removeValue(forKey: next.noticeID); return [next]
    }
    func commitBudgetAlertNotice(value: [String: ConnorJSONValue],requestID: String) throws -> Bool {
        try validateBinding(); guard depth > 0,AccountLedgerBudgetAlertNotice.isNotice(collection: "finance_plans",value: value) else { throw AccountLedgerError.invalid("预算提醒需要专用普通存储事务。") }; try AccountLedgerBudgetAlertNotice.validate(collection: "finance_plans",value: value); let id = AccountLedgerContract.text(value,"id")
        if let cached = try rows("SELECT collection,payload FROM requests WHERE owner=? AND request_id=?",[owner(),requestID]).first { let prior = try decode(cached); let priorData = try encoder.encode(prior),desiredData = try encoder.encode(value); guard cached["collection"] == "finance_plans",priorData == desiredData else { throw AccountLedgerError.invalid("同一预算提醒请求不能改变内容。") }; try AccountLedgerBudgetAlertNotice.validate(collection: "finance_plans",value: prior); return false }
        let old = try get(collection: "finance_plans",id: id); let ever = try !rows("SELECT 1 FROM records WHERE owner=? AND collection='finance_plans' AND id=? UNION SELECT 1 FROM revisions WHERE owner=? AND collection='finance_plans' AND id=? LIMIT 1",[owner(),id,owner(),id]).isEmpty; let disputed = try !rows("SELECT 1 FROM conflicts WHERE owner=? AND collection='finance_plans' AND id=? LIMIT 1",[owner(),id]).isEmpty; guard (old != nil || !ever),!disputed else { throw AccountLedgerError.invalid("预算提醒已有历史、已删除或有版本争议。") }
        try AccountLedgerBudgetAlertNotice.checkWrite(collection: "finance_plans",value: value,old: old); try writeRemote(collection: "finance_plans",value: value,deleted: false); try execute("INSERT INTO requests(owner,request_id,collection,id,payload) VALUES(?,?,'finance_plans',?,?)",[owner(),requestID,id,try json(value)]); try execute("INSERT OR REPLACE INTO outbox(owner,collection,id,revision_id,request_id,deleted) VALUES(?,'finance_plans',?,?,?,0)",[owner(),id,AccountLedgerContract.text(value,"revisionId"),requestID]); try validateBinding(); changed = true; return true
    }
}
