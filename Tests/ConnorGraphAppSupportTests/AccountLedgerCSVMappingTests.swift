import Foundation
import Testing
import ConnorGraphAgent
@testable import ConnorGraphAppSupport

// Source/static checks only in the Windows workspace; no Swift test execution.
@Suite("Explicit CSV account mappings")
struct AccountLedgerCSVMappingTests {
    typealias Record = [String: ConnorJSONValue]
    private func text(_ v: Record, _ key: String) -> String { AccountLedgerContract.text(v,key) }
    private func records(_ v: Record, _ field: String) -> [Record] { guard case let .array(a)? = v[field] else { return [] }; return a.compactMap { if case let .object(o) = $0 { return o }; return nil } }
    private func fixture() throws -> Record {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try JSONDecoder().decode(Record.self,from: Data(contentsOf: root.appendingPathComponent("docs/ledger-fixtures/csv-mapping-v1.json")))
    }
    @Test func sharedSixClientVectorAndReadOnlySQLitePreview() throws {
        let f = try fixture(); guard case let .object(book)? = f["book"], case let .object(draft)? = f["draft"], case let .object(mapping)? = f["mapping"] else { throw AccountLedgerError.invalid("样本不完整。") }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("mapping-" + UUID().uuidString); defer { try? FileManager.default.removeItem(at: root) }
        let service = AccountLedgerService(store: try AccountLedgerStore(url: root.appendingPathComponent("ledger.sqlite"),owner: { "alice" }))
        for (collection,values) in [("finance_books",[book]),("finance_accounts",records(f,"accounts")),("finance_batches",[draft]),("finance_sources",records(f,"sources")),("finance_transactions",records(f,"transactions"))] {
            for value in values { try service.store.save(collection: collection,value: value,requestID: "fixture_" + text(value,"id")) }
        }
        let before = try service.store.syncRecords().count; let preview = try service.previewCSVMapping(bookID: "book",id: text(draft,"id"),mapping: mapping)
        #expect(preview["basis"] == f["expectedBasis"]); #expect(preview["counts"] == f["expectedCounts"])
        #expect(ConnorJSONValue.array(records(preview,"rows").map { $0["status"]! }) == f["expectedStatuses"])
        let first = records(preview,"rows")[0]; guard case let .object(proposal)? = first["proposal"] else { throw AccountLedgerError.invalid("候选缺失。") }
        #expect(Data(text(proposal,"note").utf8) == Data(" =1+1 ".utf8)); #expect(preview["postedTransactionCount"] == .number(0)); #expect(try service.store.syncRecords().count == before)
        let page = try service.previewCSVMapping(bookID: "book",id: text(draft,"id"),mapping: mapping,offset: 1,limit: 1); #expect(records(page,"rows").count == 1); #expect(page["basis"] == preview["basis"])
        var bad = mapping; bad["dateColumn"] = .string("0")
        #expect(throws: AccountLedgerError.self) { try service.previewCSVMapping(bookID: "book",id: text(draft,"id"),mapping: bad) }
        bad = mapping; bad["ignored"] = .bool(true)
        #expect(throws: AccountLedgerError.self) { try service.previewCSVMapping(bookID: "book",id: text(draft,"id"),mapping: bad) }
    }
    @Test func missingSourcesAndAccountConflictsRemainInReview() throws {
        let f = try fixture(); guard case let .object(book)? = f["book"], case let .object(draft)? = f["draft"], case let .object(mapping)? = f["mapping"] else { throw AccountLedgerError.invalid("样本不完整。") }
        let raw: Record = ["draft": .object(draft),"readyForMapping": .bool(false)]
        let missing = try AccountLedgerCSVMapping.preview(book: book,raw: raw,sources: [],accounts: records(f,"accounts"),transactions: [],conflicts: [],mapping: mapping,offset: 0,limit: 100)
        #expect(records(missing,"rows").allSatisfy { $0["reason"] == .string("source_missing") })
        let conflict: Record = ["collection": .string("finance_accounts"),"id": .string("cash"),"version": .number(2)]
        let disputed = try AccountLedgerCSVMapping.preview(book: book,raw: ["draft": .object(draft),"readyForMapping": .bool(true)],sources: records(f,"sources"),accounts: records(f,"accounts"),transactions: [],conflicts: [conflict],mapping: mapping,offset: 0,limit: 100)
        #expect(records(disputed,"rows")[0]["reason"] == .string("ledger_conflict")); #expect(disputed["basis"] != f["expectedBasis"])
    }
}
