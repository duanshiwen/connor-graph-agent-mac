import Foundation
import Testing
import ConnorGraphAgent
@testable import ConnorGraphAppSupport
// Source assertions only; not compiled or executed on this host.
@Suite("Ordinary savings allocation metadata") struct AccountLedgerSavingsAllocationTests {
    typealias Record = [String: ConnorJSONValue]
    private func fixture() throws -> Record { let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent(); return try JSONDecoder().decode(Record.self,from: Data(contentsOf: root.appendingPathComponent("docs/ledger-fixtures/savings-allocation-v1.json"))) }
    private func rows(_ value: Record) throws -> [Record] { guard case let .array(array)? = value["members"] else { throw AccountLedgerError.invalid("fixture") }; return try array.map { guard case let .object(row) = $0 else { throw AccountLedgerError.invalid("fixture") }; return row } }
    @Test func independentIdentityStrictFieldsAndExplicitRelease() throws {
        let f = try fixture(); guard case let .object(expected)? = f["expectedAllocation"],case let .object(report)? = f["report"],case let .object(release)? = f["expectedRelease"] else { throw AccountLedgerError.invalid("fixture") }
        let root = try AccountLedgerSavingsAllocation.buildSet(book: "book",account: "cash",currency: "CNY",report: report,members: rows(expected),basis: AccountLedgerContract.text(expected,"basis"),reason: "",requestID: AccountLedgerContract.text(f,"requestId"),recordedAt: AccountLedgerContract.text(expected,"recordedAt")); #expect(root == expected); try AccountLedgerContract.validate(collection: "finance_plans",value: root)
        let freed = try AccountLedgerSavingsAllocation.buildRelease(old: root,members: rows(release),basis: AccountLedgerContract.text(release,"basis"),reason: AccountLedgerContract.text(release,"reason"),requestID: AccountLedgerContract.text(f,"releaseRequestId"),recordedAt: AccountLedgerContract.text(release,"recordedAt")); #expect(freed == release)
        for (key,value) in [("allocationVersion",ConnorJSONValue.string("1")),("schemaVersion",.bool(true)),("reason",.null),("parentRevisionId",.null),("recordedAt",.string("2026-02-29T12:00:00.000Z")),("recordedAt",.string("2026-01-31T24:00:00.000Z")),("basis",.string("bad")),("action",.string("verified")),("unknown",.bool(true))] { var bad = root; bad[key] = value; #expect(throws: (any Error).self) { try AccountLedgerContract.validate(collection: "finance_plans",value: bad) } }
        #expect(throws: (any Error).self) { try AccountLedgerSavingsAllocation.checkGenericWrite(collection: "finance_plans",value: root,old: nil) }; var changed = release; changed["reconciliationRevisionId"] = .string("changed_report"); #expect(throws: (any Error).self) { try AccountLedgerSavingsAllocation.checkTransition(value: changed,old: root) }
        #expect(throws: (any Error).self) { try AccountLedgerSavingsAllocation.buildRelease(old: root,members: rows(root),basis: AccountLedgerContract.text(release,"basis"),reason: "未实际释放",requestID: "not-release",recordedAt: AccountLedgerContract.text(release,"recordedAt")) }
    }
}
