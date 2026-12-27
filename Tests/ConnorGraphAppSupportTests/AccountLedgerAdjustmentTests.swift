import Foundation
import Testing
import ConnorGraphAgent
@testable import ConnorGraphAppSupport

// Source checked on Windows only; these Swift/SQLite tests have not been executed.
@Suite("Ordinary balance adjustment chains")
struct AccountLedgerAdjustmentTests {
    private func text(_ value: [String: ConnorJSONValue], _ key: String) -> String { AccountLedgerContract.text(value,key) }
    private func adjust(_ service: AccountLedgerService, book: String, account: String, observed: String, request: String, date: String = "2026-01-10") throws -> [String: ConnorJSONValue] {
        let preview = try service.reconciliationPreview(bookID: book,accountID: account,date: date,observedMinor: observed)
        return try service.adjustBalance(bookID: book,accountID: account,date: date,observedMinor: observed,expectedBasis: text(preview,"basis"),note: "核对调整",requestID: request)
    }
    @Test func adjustmentAppendsWithoutChangingOpeningIncomeOrExpense() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ledger-adjust-" + UUID().uuidString); defer { try? FileManager.default.removeItem(at: root) }
        let s = AccountLedgerService(store: try AccountLedgerStore(url: root.appendingPathComponent("ledger.sqlite"),owner: { "alice" }))
        let book = text(try s.createBook(name: "个人",currency: "CNY",timeZone: "Asia/Shanghai",requestID: "book"),"id")
        let account = text(try s.createAccount(bookID: book,name: "卡",type: "asset",openingMinor: "10000",date: "2026-01-01",requestID: "card"),"id")
        let preview = try s.reconciliationPreview(bookID: book,accountID: account,date: "2026-01-10",observedMinor: "9500")
        let node = try s.adjustBalance(bookID: book,accountID: account,date: "2026-01-10",observedMinor: "9500",expectedBasis: text(preview,"basis"),note: "盘点",requestID: "first")
        #expect(try s.adjustBalance(bookID: book,accountID: account,date: "2026-01-10",observedMinor: "9500",expectedBasis: text(preview,"basis"),note: "盘点",requestID: "first") == node)
        let summary = try s.summary(bookID: book,from: "2026-01-01",toExclusive: "2026-02-01")
        #expect(summary["netAssetsMinor"] == .string("9500")); #expect(summary["incomeMinor"] == .string("0")); #expect(summary["expenseMinor"] == .string("0")); #expect(summary["pendingTransactionIds"] == .array([]))
        #expect(try s.store.get(collection: "finance_accounts",id: account)?["openingMinor"] == .string("10000"))
        let next = try adjust(s,book: book,account: account,observed: "9000",request: "next")
        #expect(next["previousAdjustmentId"] == node["id"]); #expect(next["previousAdjustmentRevisionId"] == node["revisionId"])
        #expect(try !s.canDiscardAdjustmentCandidate(bookID: book,id: text(node,"id")))
        #expect(throws: AccountLedgerError.self) { try s.void(id: text(node,"id"),expectedRevision: text(node,"revisionId"),requestID: "bad") }
        var changed = next; changed["parentRevisionId"] = next["revisionId"]; changed["revisionId"] = .string("forged"); changed["note"] = .string("改写")
        #expect(throws: AccountLedgerError.self) { try s.store.save(collection: "finance_transactions",value: changed,requestID: "forged") }
    }
    @Test func offlineBranchesNeedAccountReviewAndLeafFirstDisposal() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ledger-adjust-branch-" + UUID().uuidString); defer { try? FileManager.default.removeItem(at: root) }
        let a = AccountLedgerService(store: try AccountLedgerStore(url: root.appendingPathComponent("a.sqlite"),owner: { "alice" }))
        let b = AccountLedgerService(store: try AccountLedgerStore(url: root.appendingPathComponent("b.sqlite"),owner: { "alice" }))
        let book = text(try a.createBook(name: "个人",currency: "CNY",timeZone: "Asia/Shanghai",requestID: "book"),"id")
        let account = text(try a.createAccount(bookID: book,name: "卡",type: "asset",openingMinor: "10000",date: "2026-01-01",requestID: "card"),"id")
        for row in try a.store.syncRecords() { try b.store.applyRemote(collection: row.collection,id: row.id,value: row.value,deleted: row.deleted,version: 1); try a.store.acknowledge(collection: row.collection,id: row.id,revisionID: row.revisionID) }
        let adopted = try adjust(a,book: book,account: account,observed: "9000",request: "chosen")
        let orphan = try adjust(b,book: book,account: account,observed: "8000",request: "orphan")
        let leaf = try adjust(b,book: book,account: account,observed: "7000",request: "leaf",date: "2026-01-09")
        for node in [orphan,leaf] { try a.store.applyRemote(collection: "finance_transactions",id: text(node,"id"),value: node,deleted: false,version: 2) }
        let remote = try #require(b.store.get(collection: "finance_accounts",id: account))
        try a.store.applyRemote(collection: "finance_accounts",id: account,value: remote,deleted: false,version: 2)
        #expect(try a.reconciliationPreview(bookID: book,accountID: account,date: "2026-01-10",observedMinor: "9000")["status"] == .string("pending"))
        #expect(try !a.canDiscardAdjustmentCandidate(bookID: book,id: text(leaf,"id")))
        try a.store.resolve(collection: "finance_accounts",id: account,expectedVersion: 2,keepLocal: true,requestID: "choose")
        #expect(try a.summary(bookID: book,from: "2026-01-01",toExclusive: "2026-02-01")["netAssetsMinor"] == .string("9000"))
        #expect(try !a.canDiscardAdjustmentCandidate(bookID: book,id: text(orphan,"id")))
        try a.discardAdjustmentCandidate(bookID: book,id: text(leaf,"id"),expectedRevision: text(leaf,"revisionId"),requestID: "close-leaf")
        let closed = try a.discardAdjustmentCandidate(bookID: book,id: text(orphan,"id"),expectedRevision: text(orphan,"revisionId"),requestID: "close-parent")
        #expect(try a.discardAdjustmentCandidate(bookID: book,id: text(orphan,"id"),expectedRevision: text(orphan,"revisionId"),requestID: "close-parent") == closed)
        #expect(try a.store.get(collection: "finance_accounts",id: account)?["adjustmentHeadId"] == adopted["id"])
        #expect(try a.reconciliationPreview(bookID: book,accountID: account,date: "2026-01-10",observedMinor: "9000")["status"] == .string("matched"))
    }
    @Test func unknownZeroStaleAndWideDifferencesUseExactIntegersAndRollback() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ledger-adjust-boundary-" + UUID().uuidString); defer { try? FileManager.default.removeItem(at: root) }
        let s = AccountLedgerService(store: try AccountLedgerStore(url: root.appendingPathComponent("ledger.sqlite"),owner: { "alice" }))
        let book = text(try s.createBook(name: "个人",currency: "CNY",timeZone: "Asia/Shanghai",requestID: "book"),"id")
        #expect(throws: AccountLedgerError.self) { try adjust(s,book: book,account: book + "_cash",observed: "100",request: "unknown") }
        let account = text(try s.createAccount(bookID: book,name: "卡",type: "asset",openingMinor: "0",date: "2026-01-01",requestID: "card"),"id")
        #expect(throws: AccountLedgerError.self) { try adjust(s,book: book,account: account,observed: "0",request: "zero") }
        let before = try s.store.get(collection: "finance_accounts",id: account)
        #expect(throws: AccountLedgerError.self) { try s.store.transaction { try adjust(s,book: book,account: account,observed: "90",request: "rollback"); throw AccountLedgerError.invalid("失败") } }
        #expect(try s.store.get(collection: "finance_accounts",id: account) == before); #expect(try s.store.list(collection: "finance_transactions",bookID: book).isEmpty)
        let preview = try s.reconciliationPreview(bookID: book,accountID: account,date: "2026-01-10",observedMinor: "100")
        try s.record(bookID: book,kind: "income",amount: "1",from: book + "_income",to: account,date: "2026-01-02",note: "收入",requestID: "income")
        #expect(throws: AccountLedgerError.self) { try s.adjustBalance(bookID: book,accountID: account,date: "2026-01-10",observedMinor: "100",expectedBasis: text(preview,"basis"),note: "",requestID: "stale") }
        try s.record(bookID: book,kind: "income",amount: "92233720368547758.07",from: book + "_income",to: account,date: "2026-01-02",note: "收入",requestID: "huge")
        #expect(throws: AccountLedgerError.self) { try adjust(s,book: book,account: account,observed: "0",request: "too-large") }
        let wide = try adjust(s,book: book,account: account,observed: "100",request: "wide")
        #expect(wide["ledgerMinor"] == .string("9223372036854775907")); #expect(try s.summary(bookID: book,from: "2026-01-01",toExclusive: "2026-02-01")["netAssetsMinor"] == .string("100"))
    }
}
