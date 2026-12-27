import Foundation
import Testing
@testable import ConnorGraphAppSupport

@Suite("Ordinary account ledger reconciliation")
struct AccountLedgerReconciliationTests {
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
