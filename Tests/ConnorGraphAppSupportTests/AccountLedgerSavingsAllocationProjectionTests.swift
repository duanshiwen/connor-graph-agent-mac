import Foundation
import Testing
import ConnorGraphAgent
@testable import ConnorGraphAppSupport
// Source assertions only. No Swift compiler, tests, simulator or device were run.
@Suite("Saved-reconciliation savings allocation projection") struct AccountLedgerSavingsAllocationProjectionTests {
    typealias Record = [String: ConnorJSONValue]
    private func fixture(_ name: String) throws -> Record { let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent(); return try JSONDecoder().decode(Record.self,from: Data(contentsOf: root.appendingPathComponent("docs/ledger-fixtures/" + name))) }
    private func object(_ value: ConnorJSONValue?) throws -> Record { guard case let .object(row)? = value else { throw AccountLedgerError.invalid("fixture") }; return row }
    private func rows(_ value: ConnorJSONValue?) throws -> [Record] { guard case let .array(array)? = value else { throw AccountLedgerError.invalid("fixture") }; return try array.map { try object($0) } }
    @Test func independentDigestsAmountsAndReleaseWithMissingDependencies() throws {
        let f = try fixture("savings-allocation-v1.json"),vectors = try fixture("savings-allocation-projection-v1.json"); let allocation = try object(f["expectedAllocation"]),report = try object(f["report"])
        for c in try rows(vectors["cases"]) { let existing = c["existing"] == .bool(true); var snapshot = AccountLedgerSavingsAllocationProjection.Snapshot(book: try object(f["book"]),accounts: try rows(f["accounts"]),transactions: try rows(f["transactions"]),plans: try rows(f["goals"]) + (existing ? [allocation] : []),reports: [report],sources: [],batches: [],conflicts: [],facts: [],today: AccountLedgerContract.text(c,"today").isEmpty ? AccountLedgerContract.text(vectors,"today") : AccountLedgerContract.text(c,"today"),context: AccountLedgerContract.text(vectors,"context"),everExisted: existing)
            if c["missingDependencies"] == .bool(true) { snapshot.accounts = []; snapshot.reports = []; snapshot.plans = [allocation] }; let action = AccountLedgerContract.text(c,"action"); let value = try object(f[action == "release" ? "expectedRelease" : "expectedAllocation"])
            let p = try AccountLedgerSavingsAllocationProjection.preview(snapshot,account: "cash",action: action,reportID: AccountLedgerContract.text(value,"reconciliationId"),reportRevision: AccountLedgerContract.text(value,"reconciliationRevisionId"),members: rows(value["members"]),reason: AccountLedgerContract.text(value,"reason")); #expect(p["basis"] == c["basis"]); #expect(p["canSubmit"] == c["canSubmit"]); #expect(p["recordedAllocationBeforeMinor"] == c["beforeMinor"]); #expect(p["recordedAllocationAfterMinor"] == c["afterMinor"]); #expect(p["availableAfterMinor"] == c["availableAfterMinor"]); #expect(p["blockingReasons"] == c["blockingReasons"])
        }
    }
}
