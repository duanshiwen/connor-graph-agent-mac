import Foundation
import Testing
import ConnorGraphAgent
@testable import ConnorGraphAppSupport

// Source/static assertions only on this host. No Swift compilation or execution.
struct AccountLedgerBudgetCarryTests {
    typealias Record = [String: ConnorJSONValue]
    private func fixture(_ name: String = "budget-carry-v1") throws -> Record { let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent(); return try JSONDecoder().decode(Record.self,from: Data(contentsOf: root.appendingPathComponent("docs/ledger-fixtures/" + name + ".json"))) }
    private func object(_ v: Record,_ k: String) throws -> Record { guard case let .object(r)? = v[k] else { throw AccountLedgerError.invalid("fixture object") }; return r }
    private func text(_ v: Record,_ k: String) -> String { AccountLedgerContract.text(v,k) }
    @Test func independentShapeIdentityAndFactoriesNeverProveFinancialCarry() throws {
        let f = try fixture(); let root = try object(f,"expectedCarry"); let d = try object(f,"expectedDisabled"); let n = try object(f,"expectedReset")
        #expect(try AccountLedgerBudgetCarry.buildSet(book: "book",source: text(root,"sourceBudgetId"),sourceRevision: text(root,"sourceBudgetRevisionId"),target: text(root,"targetBudgetId"),targetRevision: text(root,"targetBudgetRevisionId"),currency: "CNY",basis: text(root,"basis"),reason: "",request: text(f,"requestId"),recordedAt: text(root,"recordedAt")) == root)
        try AccountLedgerContract.validate(collection: "finance_plans",value: root); #expect(try AccountLedgerBudgetCarry.buildDisable(old: root,basis: text(d,"basis"),reason: text(d,"reason"),request: text(f,"disableRequestId"),recordedAt: text(d,"recordedAt")) == d)
        #expect(try AccountLedgerBudgetCarry.buildSet(book: "book",source: text(n,"sourceBudgetId"),sourceRevision: text(n,"sourceBudgetRevisionId"),target: text(n,"targetBudgetId"),targetRevision: text(n,"targetBudgetRevisionId"),currency: "CNY",basis: text(n,"basis"),reason: text(n,"reason"),request: text(f,"resetRequestId"),recordedAt: text(n,"recordedAt"),old: d) == n)
        let cases: [(String,ConnorJSONValue)] = [("carryVersion",.string("1")),("enabled",.number(1)),("enabled",.bool(false)),("scope",.string("total")),("reason",.null),("recordedAt",.string("2026-02-30T00:00:00.000Z")),("recordedAt",.string("2026-02-01T00:00:60.000Z")),("sourceBudgetId",.string("bad\n")),("basis",.string("x")),("parentRevisionId",.null),("kind",.string("other"))]
        for (key,v) in cases { var bad = root; bad[key] = v; #expect(throws: (any Error).self) { try AccountLedgerContract.validate(collection: "finance_plans",value: bad) } }; var blank = d; blank["reason"] = .string(" \t\n"); #expect(throws: (any Error).self) { try AccountLedgerContract.validate(collection: "finance_plans",value: blank) }; var changed = d; changed["sourceBudgetRevisionId"] = .string("another_revision"); try AccountLedgerContract.validate(collection: "finance_plans",value: changed); #expect(throws: (any Error).self) { try AccountLedgerBudgetCarry.checkTransition(value: changed,old: root) }
    }
    @Test func genericStoreCannotWriteOrDeleteCarryWithoutActualPreview() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("budget-carry-" + UUID().uuidString); defer { try? FileManager.default.removeItem(at: directory) }; let store = try AccountLedgerStore(url: directory.appendingPathComponent("a.sqlite"),owner: { "alice" }); let f = try fixture(); let root = try object(f,"expectedCarry"); let book = try object(fixture("budget-v1"),"book"); _ = try store.applyRemote(collection: "finance_books",id: "book",value: book,deleted: false,version: 1)
        #expect(throws: (any Error).self) { try store.save(collection: "finance_plans",value: root,requestID: "generic-carry") }; #expect(try store.get(collection: "finance_plans",id: text(root,"id")) == nil)
        _ = try store.applyRemote(collection: "finance_plans",id: text(root,"id"),value: root,deleted: false,version: 1); let disabled = try object(f,"expectedDisabled"); #expect(throws: (any Error).self) { try store.save(collection: "finance_plans",value: disabled,requestID: "generic-disable") }; #expect(throws: (any Error).self) { try store.save(collection: "finance_plans",value: disabled,requestID: "generic-delete",deleted: true) }; #expect(throws: (any Error).self) { try AccountLedgerBudgetCarry.checkGenericWrite(collection: "finance_plans",value: disabled,old: root) }; #expect(try store.list(collection: "finance_transactions",bookID: "book").isEmpty)
    }
}
