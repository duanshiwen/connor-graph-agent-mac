import Foundation
import Testing
import ConnorGraphAgent
@testable import ConnorGraphAppSupport

private final class LedgerTestIdentity: @unchecked Sendable {
    private let lock = NSLock()
    private var value = "alice"
    private var generation = 0
    func owner() -> String { lock.lock(); defer { lock.unlock() }; return value }
    func stamp() -> String { lock.lock(); defer { lock.unlock() }; return value + "|" + String(generation) }
    func switchTo(_ next: String) { lock.lock(); defer { lock.unlock() }; value = next; generation += 1 }
}

@Suite("Ordinary account ledger reconciliation")
struct AccountLedgerReconciliationTests {
    @Test func optionalStateFlagsRequireActualJSONBooleans() throws {
        for field in ["openingKnown","archived","voided"] { let collection = field == "voided" ? "finance_transactions" : "finance_accounts"; let r: [String: ConnorJSONValue] = ["schemaVersion": .number(2),"id": .string("record"),"bookId": .string("book"),"revisionId": .string("revision"),"name": .string("分类"),"accountType": .string("expense"),"kind": .string("expense"),"businessDate": .string("2026-01-02"),"entries": .array([.object(["accountId": .string("cash"),"amountMinor": .string("-1")]),.object(["accountId": .string("expense"),"amountMinor": .string("1")])])]; try AccountLedgerContract.validate(collection: collection,value: r)
            for flag in [false,true] { var value = r; value[field] = .bool(flag); try AccountLedgerContract.validate(collection: collection,value: value) }; let invalid: [ConnorJSONValue] = [.string("false"),.string("true"),.number(0),.number(1),.null,.array([]),.object([:])]; for flag in invalid { var value = r; value[field] = flag; #expect(throws: AccountLedgerError.self) { try AccountLedgerContract.validate(collection: collection,value: value) } }
        }
    }
    @Test func amountsAndIdentifiersRequireCompleteLiteralMatches() throws {
        for bad in ["1\n","-1\n","0\n","1\r\n","1\u{2028}"] { #expect(throws: AccountLedgerError.self) { try AccountLedgerContract.minor(bad) } }
        for currency in ["CNY","JPY"] { #expect(throws: AccountLedgerError.self) { try AccountLedgerContract.parseAmount("1\n",currency: currency) } }; #expect(throws: AccountLedgerError.self) { try AccountLedgerContract.parseAmount("1.23\n",currency: "CNY") }; #expect(throws: AccountLedgerError.self) { try AccountLedgerContract.parseBalance("0.00\n",currency: "CNY") }
        for field in ["id","bookId","revisionId","parentRevisionId"] { var r = AccountLedgerContract.newRecord(id: "acct",bookID: "book"); r["name"] = .string("现金"); r["accountType"] = .string("asset"); r["openingKnown"] = .bool(false); r[field] = .string("bad\n"); #expect(throws: AccountLedgerError.self) { try AccountLedgerContract.validate(collection: "finance_accounts",value: r) } }
    }
    @Test func categoryLifecyclePreservesPostingAmountsAndHistory() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("connor-ledger-category-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let s = AccountLedgerService(store: try AccountLedgerStore(url: root.appendingPathComponent("ledger.sqlite"),owner: { "alice" }))
        let book = AccountLedgerContract.text(try s.createBook(name: "个人",currency: "CNY",timeZone: "Asia/Shanghai",requestID: "book"),"id")
        let bank = AccountLedgerContract.text(try s.createAccount(bookID: book,name: "银行",type: "asset",openingMinor: "100000",date: "2026-01-01",requestID: "bank"),"id")
        let food = try s.createCategory(bookID: book,name: " 餐饮 ",categoryType: "expense",requestID: "food"); let salary = try s.createCategory(bookID: book,name: "工资",categoryType: "income",requestID: "salary")
        #expect(try s.createCategory(bookID: book,name: "餐饮",categoryType: "expense",requestID: "food") == food)
        let id = AccountLedgerContract.text(food,"id"); let revision = AccountLedgerContract.text(food,"revisionId")
        let lunch = try s.record(bookID: book,kind: "expense",amount: "38",from: bank,to: id,date: "2026-01-02",note: "午饭",requestID: "lunch")
        try s.record(bookID: book,kind: "income",amount: "100",from: AccountLedgerContract.text(salary,"id"),to: bank,date: "2026-01-03",note: "收入",requestID: "income")
        let renamed = try s.renameCategory(bookID: book,id: id,name: "外出用餐",expectedRevision: revision,requestID: "rename")
        #expect(try s.renameCategory(bookID: book,id: id,name: "外出用餐",expectedRevision: revision,requestID: "rename") == renamed)
        #expect(throws: AccountLedgerError.self) { try s.renameCategory(bookID: book,id: id,name: "旧版本",expectedRevision: revision,requestID: "stale") }
        let summary = try s.summary(bookID: book,from: "2026-01-01",toExclusive: "2026-02-01"); #expect(summary["expenseMinor"] == .string("3800")); #expect(summary["incomeMinor"] == .string("10000")); #expect(summary["netAssetsMinor"] == .string("106200"))
        #expect(try s.store.get(collection: "finance_transactions",id: AccountLedgerContract.text(lunch,"id")) == lunch)
        let archived = try s.setCategoryArchived(bookID: book,id: id,archived: true,expectedRevision: AccountLedgerContract.text(renamed,"revisionId"),requestID: "archive")
        #expect(throws: AccountLedgerError.self) { try s.record(bookID: book,kind: "expense",amount: "1",from: bank,to: id,date: "2026-01-04",note: "新消费",requestID: "blocked") }
        try s.void(id: AccountLedgerContract.text(lunch,"id"),expectedRevision: AccountLedgerContract.text(lunch,"revisionId"),requestID: "void")
        try s.setCategoryArchived(bookID: book,id: id,archived: false,expectedRevision: AccountLedgerContract.text(archived,"revisionId"),requestID: "reopen")
        try s.record(bookID: book,kind: "expense",amount: "1",from: bank,to: id,date: "2026-01-04",note: "新消费",requestID: "fresh")
        #expect(try s.summary(bookID: book,from: "2026-01-01",toExclusive: "2026-02-01")["expenseMinor"] == .string("100")); #expect(try s.store.history(collection: "finance_accounts",id: id).count == 4)
        #expect(throws: AccountLedgerError.self) { try s.createCategory(bookID: book,name: "银行",categoryType: "asset",requestID: "invalid") }
        #expect(throws: AccountLedgerError.self) { try s.renameCategory(bookID: book,id: bank,name: "改资金账户",expectedRevision: "any",requestID: "wrong") }
    }
    @Test func competingOpeningCanBeDiscardedAfterAccountReview() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("connor-ledger-candidate-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let a = AccountLedgerService(store: try AccountLedgerStore(url: root.appendingPathComponent("a.sqlite"),owner: { "alice" }))
        let b = AccountLedgerService(store: try AccountLedgerStore(url: root.appendingPathComponent("b.sqlite"),owner: { "alice" }))
        let book = AccountLedgerContract.text(try a.createBook(name: "个人",currency: "CNY",timeZone: "Asia/Shanghai",requestID: "book"),"id")
        for row in try a.store.syncRecords() {
            try b.store.applyRemote(collection: row.collection,id: row.id,value: row.value,deleted: row.deleted,version: 1)
            try a.store.acknowledge(collection: row.collection,id: row.id,revisionID: row.revisionID)
        }
        let account = book + "_cash"; let old = try #require(a.store.get(collection: "finance_accounts",id: account)); let revision = AccountLedgerContract.text(old,"revisionId")
        let adopted = try a.completeOpening(bookID: book,accountID: account,openingMinor: "100000",date: "2026-01-02",expectedRevision: revision,requestID: "opening-a")
        let remote = try b.completeOpening(bookID: book,accountID: account,openingMinor: "200000",date: "2026-01-01",expectedRevision: revision,requestID: "opening-b")
        let candidateID = AccountLedgerContract.text(remote,"openingTransactionId"); let candidate = try #require(b.store.get(collection: "finance_transactions",id: candidateID))
        try a.store.applyRemote(collection: "finance_transactions",id: candidateID,value: candidate,deleted: false,version: 2)
        try a.store.applyRemote(collection: "finance_accounts",id: account,value: remote,deleted: false,version: 2)
        #expect(try !a.canDiscardOpeningCandidate(bookID: book,id: candidateID))
        try a.store.resolve(collection: "finance_accounts",id: account,expectedVersion: 2,keepLocal: true,requestID: "choose-a")
        #expect(try a.canDiscardOpeningCandidate(bookID: book,id: candidateID))
        #expect(try !a.canDiscardOpeningCandidate(bookID: book,id: AccountLedgerContract.text(adopted,"openingTransactionId")))
        var forged = candidate; forged["revisionId"] = .string("forged"); forged["parentRevisionId"] = candidate["revisionId"]; forged["voided"] = .bool(true); forged["note"] = .string("改写原件")
        #expect(throws: AccountLedgerError.self) { try a.store.save(collection: "finance_transactions",value: forged,requestID: "forged") }
        let discarded = try a.discardOpeningCandidate(bookID: book,id: candidateID,expectedRevision: AccountLedgerContract.text(candidate,"revisionId"),requestID: "discard")
        #expect(try a.discardOpeningCandidate(bookID: book,id: candidateID,expectedRevision: AccountLedgerContract.text(candidate,"revisionId"),requestID: "discard") == discarded)
        let summary = try a.summary(bookID: book,from: "2026-01-01",toExclusive: "2026-02-01")
        #expect(summary["netAssetsMinor"] == .string("100000")); #expect(summary["pendingTransactionIds"] == .array([]))
        #expect(try a.store.history(collection: "finance_transactions",id: candidateID).count == 2)
    }
    @Test func ordinaryToolsRequireTheOriginalRuntimeContext() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("connor-ledger-run-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let identity = LedgerTestIdentity()
        let service = AccountLedgerService(store: try AccountLedgerStore(url: root.appendingPathComponent("ledger.sqlite"), owner: { identity.owner() }, context: { identity.stamp() }))
        let query = AccountLedgerQueryTool(service: service); let write = AccountLedgerWriteTool(service: service)
        let registry = AgentToolRegistry(tools: [query,write])
        var context = AgentToolExecutionContext(runID: "run",sessionID: "session",groupID: "default",userPrompt: "财务",toolCallID: "call",policyEngine: AgentPolicyEngine(permissionMode: .allowAll))
        context.runScopes = registry.captureRunScopes()
        let list = try await query.execute(arguments: AgentToolArguments(json: #"{"action":"list"}"#), context: context)
        #expect(list.contentText == "[]")
        identity.switchTo("bob"); identity.switchTo("alice")
        do {
            _ = try await write.execute(arguments: AgentToolArguments(json: #"{"action":"create_book","name":"过期","requestId":"expired"}"#), context: context)
            Issue.record("A delayed model or approval used a later account context")
        } catch { }
        #expect(try service.store.list(collection: "finance_books").isEmpty)
        context.runScopes = registry.captureRunScopes()
        _ = try await write.execute(arguments: AgentToolArguments(json: #"{"action":"create_book","name":"当前","requestId":"fresh"}"#), context: context)
        #expect(try service.store.list(collection: "finance_books").count == 1)
    }
    @Test func sessionChangesExpireOldWorkAndRollbackSQLite() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("connor-ledger-context-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("ledger.sqlite"); let identity = LedgerTestIdentity()
        let store = try AccountLedgerStore(url: url, owner: { identity.owner() }, context: { identity.stamp() })
        let service = AccountLedgerService(store: store); let opened = store.contextStamp
        identity.switchTo("bob"); identity.switchTo("alice")
        #expect(throws: AccountLedgerError.self) { try store.inContext(expected: opened) { try service.createBook(name: "过期", currency: "CNY", timeZone: "Asia/Shanghai", requestID: "expired") } }
        #expect(throws: AccountLedgerError.self) {
            try store.transaction {
                try service.createBook(name: "回滚", currency: "CNY", timeZone: "Asia/Shanghai", requestID: "rollback")
                identity.switchTo("bob")
                #expect(throws: AccountLedgerError.self) { try store.list(collection: "finance_books") }
            }
        }
        let alice = try AccountLedgerStore(url: url, owner: { "alice" })
        #expect(try alice.list(collection: "finance_books").isEmpty)
        #expect(try alice.syncRecords().isEmpty)
        identity.switchTo("alice")
        try service.createBook(name: "重新打开", currency: "CNY", timeZone: "Asia/Shanghai", requestID: "fresh")
        #expect(try alice.list(collection: "finance_books").count == 1)
    }
    @Test func unknownCashOpeningCanBeConfirmedOnce() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("connor-ledger-fill-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let s = AccountLedgerService(store: try AccountLedgerStore(url: root.appendingPathComponent("ledger.sqlite"),owner: { "test" })); let book = try s.createBook(name: "个人",currency: "CNY",timeZone: "Asia/Shanghai",requestID: "book"); let b = AccountLedgerContract.text(book,"id"); let id = b + "_cash"; let old = try #require(s.store.get(collection: "finance_accounts",id: id)); let revision = AccountLedgerContract.text(old,"revisionId")
        #expect(old["openingKnown"] == .bool(false)); try s.record(bookID: b,kind: "expense",amount: "38",from: id,to: b + "_expense",date: "2026-01-02",note: "消费",requestID: "expense")
        #expect(throws: AccountLedgerError.self) { try s.completeOpening(bookID: b,accountID: id,openingMinor: "100000",date: "2026-01-03",expectedRevision: revision,requestID: "late") }
        #expect(try s.store.get(collection: "finance_accounts",id: id) == old)
        let filled = try s.completeOpening(bookID: b,accountID: id,openingMinor: "100000",date: "2026-01-01",expectedRevision: revision,requestID: "fill")
        #expect(try s.completeOpening(bookID: b,accountID: id,openingMinor: "100000",date: "2026-01-01",expectedRevision: revision,requestID: "fill") == filled)
        let summary = try s.summary(bookID: b,from: "2026-01-01",toExclusive: "2026-02-01"); #expect(summary["netAssetsMinor"] == .string("96200")); #expect(summary["expenseMinor"] == .string("3800")); #expect(summary["unknownOpeningAccounts"] == .number(0)); #expect(try s.store.list(collection: "finance_transactions",bookID: b).count == 2)
        #expect(throws: AccountLedgerError.self) { try s.completeOpening(bookID: b,accountID: id,openingMinor: "200000",date: "2026-01-01",expectedRevision: AccountLedgerContract.text(filled,"revisionId"),requestID: "again") }
        let zero = try s.createAccount(bookID: b,name: "零期初",type: "asset",openingMinor: nil,date: "2026-01-01",requestID: "zero"); try s.completeOpening(bookID: b,accountID: AccountLedgerContract.text(zero,"id"),openingMinor: "0",date: "2026-01-01",expectedRevision: AccountLedgerContract.text(zero,"revisionId"),requestID: "fill-zero"); #expect(try s.store.list(collection: "finance_transactions",bookID: b).count == 2)
        let card = try s.createAccount(bookID: b,name: "信用卡",type: "liability",openingMinor: nil,date: "2026-01-01",requestID: "card"); try s.completeOpening(bookID: b,accountID: AccountLedgerContract.text(card,"id"),openingMinor: "20000",date: "2026-01-01",expectedRevision: AccountLedgerContract.text(card,"revisionId"),requestID: "fill-card"); #expect(try s.summary(bookID: b,from: "2026-01-01",toExclusive: "2026-02-01")["netAssetsMinor"] == .string("76200"))
    }
    @Test func partialOpeningArrivalDoesNotClaimAZeroBalance() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("connor-ledger-opening-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("ledger.sqlite"); let source = AccountLedgerService(store: try AccountLedgerStore(url: url,owner: { "alice" })); let receive = AccountLedgerService(store: try AccountLedgerStore(url: url,owner: { "bob" }))
        let b = try source.createBook(name: "个人",currency: "CNY",timeZone: "Asia/Shanghai",requestID: "book"); let book = AccountLedgerContract.text(b,"id")
        let a = try source.createAccount(bookID: book,name: "银行",type: "asset",openingMinor: "100000",date: "2026-01-01",requestID: "bank"); let id = AccountLedgerContract.text(a,"id"); let openingID = AccountLedgerContract.text(a,"openingTransactionId")
        let opening = try #require(source.store.get(collection: "finance_transactions",id: openingID)); let expense = try source.record(bookID: book,kind: "expense",amount: "10",from: id,to: book + "_expense",date: "2026-01-02",note: "消费",requestID: "expense")
        try receive.store.applyRemote(collection: "finance_books",id: book,value: b,deleted: false,version: 1)
        for a in try source.store.list(collection: "finance_accounts",bookID: book) where AccountLedgerContract.text(a,"id") != book + "_opening" { try receive.store.applyRemote(collection: "finance_accounts",id: AccountLedgerContract.text(a,"id"),value: a,deleted: false,version: 1) }
        try receive.store.applyRemote(collection: "finance_transactions",id: AccountLedgerContract.text(expense,"id"),value: expense,deleted: false,version: 1)
        func checkPending() throws {
            let summary = try receive.summary(bookID: book,from: "2026-01-01",toExclusive: "2026-02-01"); #expect(summary["pendingAccountCount"] == .number(1)); #expect(summary["netAssetsMinor"] == .string("0")); #expect(summary["expenseMinor"] == .string("0"))
            if case .object(let balances)? = summary["balances"] { #expect(balances[id] == nil) } else { Issue.record("Missing balances projection") }
            let preview = try receive.reconciliationPreview(bookID: book,accountID: id,date: "2026-01-31",observedMinor: "99000"); #expect(preview["status"] == .string("pending")); #expect(preview["ledgerMinor"] == .null)
        }
        try checkPending(); try receive.store.applyRemote(collection: "finance_transactions",id: openingID,value: opening,deleted: false,version: 1); try checkPending()
        let equity = try #require(source.store.get(collection: "finance_accounts",id: book + "_opening")); try receive.store.applyRemote(collection: "finance_accounts",id: book + "_opening",value: equity,deleted: false,version: 1)
        let complete = try receive.summary(bookID: book,from: "2026-01-01",toExclusive: "2026-02-01"); #expect(complete["pendingAccountCount"] == .number(0)); #expect(complete["netAssetsMinor"] == .string("99000")); #expect(complete["expenseMinor"] == .string("1000"))
        var duplicate = opening; duplicate["id"] = .string("duplicate_opening"); duplicate["revisionId"] = .string("duplicate_revision")
        #expect(throws: AccountLedgerError.self) { try source.submit(duplicate,requestID: "duplicate") }
    }
    @Test func zeroAndSignedBalancesPreservePostingConstraints() throws {
        for zero in ["0","0.0","0.00","-0","-0.00"] { #expect(try AccountLedgerContract.parseBalance(zero,currency: "CNY") == "0") }
        #expect(try AccountLedgerContract.parseBalance("-38",currency: "CNY") == "-3800"); #expect(try AccountLedgerContract.parseBalance("-38",currency: "JPY") == "-38")
        #expect(try AccountLedgerContract.parseBalance("92233720368547758.07",currency: "CNY") == "9223372036854775807"); #expect(try AccountLedgerContract.parseBalance("-92233720368547758.07",currency: "CNY") == "-9223372036854775807")
        for bad in ["01","1e2","+1","--1","1.234","92233720368547758.08"] { #expect(throws: AccountLedgerError.self) { try AccountLedgerContract.parseBalance(bad,currency: "CNY") } }
        #expect(throws: AccountLedgerError.self) { try AccountLedgerContract.parseBalance("0.00",currency: "JPY") }; #expect(throws: AccountLedgerError.self) { try AccountLedgerContract.parseAmount("0.00",currency: "CNY") }; #expect(throws: AccountLedgerError.self) { try AccountLedgerContract.parseAmount("-38",currency: "CNY") }
    }
    @Test func archivedAccountKeepsTotalsAndCanVoidExistingPostings() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("connor-ledger-archive-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try AccountLedgerStore(url: root.appendingPathComponent("ledger.sqlite"),owner: { "test" }); let s = AccountLedgerService(store: store)
        let b = AccountLedgerContract.text(try s.createBook(name: "个人",currency: "CNY",timeZone: "Asia/Shanghai",requestID: "book"),"id")
        let a = try s.createAccount(bookID: b,name: "银行",type: "asset",openingMinor: "100000",date: "2026-01-01",requestID: "bank"); let id = AccountLedgerContract.text(a,"id"); let revision = AccountLedgerContract.text(a,"revisionId")
        let expense = try s.record(bookID: b,kind: "expense",amount: "10",from: id,to: b + "_expense",date: "2026-01-02",note: "消费",requestID: "expense")
        let archived = try s.setAccountArchived(bookID: b,accountID: id,archived: true,expectedRevision: revision,requestID: "archive")
        #expect(try s.setAccountArchived(bookID: b,accountID: id,archived: true,expectedRevision: revision,requestID: "archive") == archived)
        let summary = try s.summary(bookID: b,from: "2026-01-01",toExclusive: "2026-02-01"); #expect(summary["netAssetsMinor"] == .string("99000")); #expect(summary["expenseMinor"] == .string("1000")); #expect(summary["pendingTransactionCount"] == .number(0))
        #expect(throws: AccountLedgerError.self) { try s.record(bookID: b,kind: "expense",amount: "1",from: id,to: b + "_expense",date: "2026-01-03",note: "新消费",requestID: "new") }
        try s.void(id: AccountLedgerContract.text(expense,"id"),expectedRevision: AccountLedgerContract.text(expense,"revisionId"),requestID: "void")
        #expect(try s.summary(bookID: b,from: "2026-01-01",toExclusive: "2026-02-01")["netAssetsMinor"] == .string("100000"))
        #expect(throws: AccountLedgerError.self) { try s.setAccountArchived(bookID: b,accountID: id,archived: false,expectedRevision: revision,requestID: "stale") }
        try s.setAccountArchived(bookID: b,accountID: id,archived: false,expectedRevision: AccountLedgerContract.text(archived,"revisionId"),requestID: "unarchive")
        try s.record(bookID: b,kind: "income",amount: "1",from: b + "_income",to: id,date: "2026-01-04",note: "收入",requestID: "income")
        #expect(try s.summary(bookID: b,from: "2026-01-01",toExclusive: "2026-02-01")["netAssetsMinor"] == .string("100100"))
    }
    @Test func canonicalDigestMatchesOtherClients() throws {
        let book: [String: ConnorJSONValue] = ["id": .string("book"),"revisionId": .string("book_revision")]
        let bank: [String: ConnorJSONValue] = ["id": .string("bank"),"bookId": .string("book"),"revisionId": .string("account_revision"),"accountType": .string("asset"),"openingKnown": .bool(true)]
        let expense: [String: ConnorJSONValue] = ["id": .string("expense"),"bookId": .string("book"),"revisionId": .string("expense_revision"),"accountType": .string("expense")]
        let tx: [String: ConnorJSONValue] = ["id": .string("tx"),"bookId": .string("book"),"revisionId": .string("tx_revision"),"kind": .string("expense"),"businessDate": .string("2026-01-02"),"entries": .array([.object(["accountId": .string("expense"),"amountMinor": .string("100")]),.object(["accountId": .string("bank"),"amountMinor": .string("-100")])])]
        let p = try AccountLedgerReconciliation.preview(book: book,accounts: [expense,bank],transactions: [tx],conflicts: [],accountID: "bank",date: "2026-01-31",observed: "-100")
        #expect(p["status"] == .string("matched"))
        #expect(p["basis"] == .string("94f1fc5bbf560c77938b3965450afbb9b118cedb9d3720304dac1c4d5a60c62e"))
    }
    @Test func unknownOpeningObservationCannotClaimAMatchedBalance() throws {
        let book: [String: ConnorJSONValue] = ["id": .string("book"),"revisionId": .string("book_revision")]
        let a: [String: ConnorJSONValue] = ["id": .string("card"),"bookId": .string("book"),"revisionId": .string("card_revision"),"accountType": .string("liability"),"openingKnown": .bool(false)]
        let p = try AccountLedgerReconciliation.preview(book: book,accounts: [a],transactions: [],conflicts: [],accountID: "card",date: "2026-01-31",observed: "-20000")
        #expect(p["status"] == .string("opening_unknown")); #expect(p["ledgerMinor"] == .null); #expect(p["differenceMinor"] == .null)
    }
}
