import Foundation
import Testing
@testable import ConnorGraphAppSupport

@Suite("Ordinary account ledger reconciliation")
struct AccountLedgerReconciliationTests {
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
