import Foundation
import Testing
import ConnorGraphAgent
@testable import ConnorGraphAppSupport
// Assertions are source only on this host; no Swift compilation or execution.
@Suite("Monthly recurrence calendar") struct AccountLedgerRecurrenceTests {
    @Test func independentMonthEndVectorsAndFinalCalendarMonth() throws {
        typealias Record = [String: ConnorJSONValue]
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let f = try JSONDecoder().decode(Record.self,from: Data(contentsOf: root.appendingPathComponent("docs/ledger-fixtures/recurrence-calendar-v1.json")))
        guard case let .array(cases)? = f["cases"] else { throw AccountLedgerError.invalid("fixture") }
        for item in cases { guard case let .object(c) = item else { throw AccountLedgerError.invalid("fixture") }; let p = try AccountLedgerRecurrence.preview(startDate: AccountLedgerContract.text(c,"startDate"),anchorDay: AccountLedgerImportDraft.integer(c,"anchorDay") ?? 0,intervalMonths: AccountLedgerImportDraft.integer(c,"intervalMonths") ?? 0,from: AccountLedgerContract.text(c,"fromDate"),toExclusive: AccountLedgerContract.text(c,"toExclusive")); let rows = AccountLedgerReviewUI.rows(p).map { $0["businessDate"] ?? .null }; #expect(ConnorJSONValue.array(rows) == c["dates"]) }
        let last = try AccountLedgerRecurrence.preview(startDate: "0001-01-31",anchorDay: 31,intervalMonths: 1,from: "0001-01-01",toExclusive: "10000-01-01",offset: 119987,limit: 1); #expect(last["totalCount"] == .number(119988)); #expect(AccountLedgerReviewUI.rows(last).first?["businessDate"] == .string("9999-12-31"))
        #expect(throws: (any Error).self) { try AccountLedgerRecurrence.preview(startDate: "2026-01-30",anchorDay: 31,intervalMonths: 1,from: "2026-01-01",toExclusive: "2027-01-01") }
    }
}
