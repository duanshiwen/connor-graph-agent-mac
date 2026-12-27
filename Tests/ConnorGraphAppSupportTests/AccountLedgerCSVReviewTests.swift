import Foundation
import Testing
import ConnorGraphAgent
@testable import ConnorGraphAppSupport

// Source/static checks only on this host; no Swift compiler, test or device execution.
@Suite("Saved CSV review snapshots")
struct AccountLedgerCSVReviewTests {
    typealias Record = [String: ConnorJSONValue]
    private func text(_ v: Record, _ k: String) -> String { AccountLedgerContract.text(v,k) }
    private func record(_ v: Record, _ k: String) throws -> Record { guard case let .object(o)? = v[k] else { throw AccountLedgerError.invalid("样本字段缺失。") }; return o }
    private func array(_ v: Record, _ k: String) -> [ConnorJSONValue] { if case let .array(a)? = v[k] { return a }; return [] }
    private func records(_ v: Record, _ k: String) -> [Record] { array(v,k).compactMap { if case let .object(o) = $0 { return o }; return nil } }
    private func fixture(_ name: String) throws -> Record { let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent(); return try JSONDecoder().decode(Record.self,from: Data(contentsOf: root.appendingPathComponent("docs/ledger-fixtures/" + name + ".json"))) }
    private func seed(_ service: AccountLedgerService, _ f: Record) throws { for (collection,values) in [("finance_books",[try record(f,"book")]),("finance_accounts",records(f,"accounts")),("finance_batches",[try record(f,"draft")]),("finance_sources",records(f,"sources")),("finance_transactions",records(f,"transactions"))] { for v in values { try service.store.save(collection: collection,value: v,requestID: "fixture_" + text(v,"id")) } } }
    private func save(_ s: AccountLedgerService, _ f: Record, _ decisions: [ConnorJSONValue], _ request: String = "review") throws -> Record { try s.saveCSVReview(bookID: "book",draftID: text(record(f,"draft"),"id"),mapping: record(f,"mapping"),expectedBasis: text(f,"expectedBasis"),decisions: decisions,requestID: request) }
    @Test func commonVectorAndSQLiteReviewHaveNoFinancialEffect() throws {
        let rootURL = FileManager.default.temporaryDirectory.appendingPathComponent("review-" + UUID().uuidString); defer { try? FileManager.default.removeItem(at: rootURL) }
        let s = AccountLedgerService(store: try AccountLedgerStore(url: rootURL.appendingPathComponent("ledger.sqlite"),owner: { "alice" })); let f = try fixture("csv-mapping-v1"); let vector = try fixture("csv-review-v1"); try seed(s,f)
        let before = try s.summary(bookID: "book",from: "2026-01-01",toExclusive: "2026-02-01"); let pending = try s.store.syncRecords().count; let root = try save(s,f,array(vector,"decisions")); let id = text(root,"id")
        #expect(root["requestDigest"] == vector["expectedRequestDigest"]); #expect(root["reviewDigest"] == vector["expectedReviewDigest"]); #expect(root["counts"] == vector["expectedCounts"]); #expect(try save(s,f,array(vector,"decisions")) == root); #expect(try s.store.syncRecords().count == pending + 7)
        let view = try s.csvReviewPreview(bookID: "book",id: id); #expect(view["complete"] == .bool(true)); #expect(view["isCurrentBasis"] == .bool(true)); #expect(view["postedTransactionCount"] == .number(0)); #expect(try s.store.list(collection: "finance_transactions",bookID: "book").count == 1); #expect(try s.summary(bookID: "book",from: "2026-01-01",toExclusive: "2026-02-01") == before); #expect(records(try s.csvReviewPreview(bookID: "book",id: id,offset: 1,limit: 1),"rows").count == 1)
        let prepared = try s.prepareCSVReviewEdit(bookID: "book",id: id,expectedRevisionID: text(root,"revisionId")); #expect(array(prepared,"decisions").count == 4)
        let continued = try s.saveCSVReview(bookID: "book",draftID: text(record(prepared,"draft"),"id"),mapping: record(prepared,"mapping"),expectedBasis: text(record(prepared,"preview"),"basis"),decisions: array(prepared,"decisions"),requestID: "continued"); #expect(continued["reviewDigest"] == root["reviewDigest"])
        #expect(throws: AccountLedgerError.self) { try s.prepareCSVReviewEdit(bookID: "book",id: id,expectedRevisionID: "stale") }
        var changed = root; changed["parentRevisionId"] = root["revisionId"]; changed["revisionId"] = .string("changed")
        #expect(throws: AccountLedgerError.self) { try s.store.save(collection: "finance_batches",value: changed,requestID: "changed") }; #expect(throws: AccountLedgerError.self) { try save(s,f,[]) }
    }
    @Test func staleInvalidAndFailedReviewsLeaveNoPartialSnapshot() throws {
        let rootURL = FileManager.default.temporaryDirectory.appendingPathComponent("review-failure-" + UUID().uuidString); defer { try? FileManager.default.removeItem(at: rootURL) }
        let s = AccountLedgerService(store: try AccountLedgerStore(url: rootURL.appendingPathComponent("ledger.sqlite"),owner: { "alice" })); let f = try fixture("csv-mapping-v1"); let vector = try fixture("csv-review-v1"); try seed(s,f); let before = try s.store.syncRecords().count
        let invalid: [ConnorJSONValue] = [.object(["rowIndex": .number(4),"action": .string("include"),"note": .string("无效日期")])]
        #expect(throws: AccountLedgerError.self) { try save(s,f,invalid,"invalid") }
        #expect(throws: AccountLedgerError.self) { try s.store.transaction { _ = try save(s,f,array(vector,"decisions")); throw AccountLedgerError.invalid("失败") } }
        #expect(try s.store.syncRecords().count == before); #expect(try s.store.list(collection: "finance_batches",bookID: "book").allSatisfy { text($0,"kind") != "csv_review" })
        let saved = try save(s,f,[],"pending"); #expect(saved["counts"] == f["expectedCounts"]); try s.void(id: "tx",expectedRevision: "tx_revision",requestID: "void"); #expect(try save(s,f,[],"pending") == saved); #expect(try s.csvReviewPreview(bookID: "book",id: text(saved,"id"))["isCurrentBasis"] == .bool(false))
    }
    @Test func outOfOrderReviewSyncRequiresEveryMember() throws {
        let rootURL = FileManager.default.temporaryDirectory.appendingPathComponent("review-sync-" + UUID().uuidString); defer { try? FileManager.default.removeItem(at: rootURL) }
        let a = AccountLedgerService(store: try AccountLedgerStore(url: rootURL.appendingPathComponent("a.sqlite"),owner: { "alice" })); let b = AccountLedgerService(store: try AccountLedgerStore(url: rootURL.appendingPathComponent("b.sqlite"),owner: { "alice" })); let f = try fixture("csv-mapping-v1"); let vector = try fixture("csv-review-v1"); try seed(a,f)
        for r in try a.store.syncRecords() { try b.store.applyRemote(collection: r.collection,id: r.id,value: r.value,deleted: r.deleted,version: 1); try a.store.acknowledge(collection: r.collection,id: r.id,revisionID: r.revisionID) }
        let root = try save(a,f,array(vector,"decisions")); let id = text(root,"id"); try b.store.applyRemote(collection: "finance_batches",id: id,value: root,deleted: false,version: 2)
        let missing = try b.csvReviewPreview(bookID: "book",id: id); #expect(missing["complete"] == .bool(false)); #expect(missing["missingRowCount"] == .number(6))
        for r in try a.store.list(collection: "finance_sources",bookID: "book").reversed() where text(r,"kind") == "csv_review_row" { try b.store.applyRemote(collection: "finance_sources",id: text(r,"id"),value: r,deleted: false,version: 2) }
        #expect(try b.csvReviewPreview(bookID: "book",id: id)["complete"] == .bool(true)); #expect(try b.store.list(collection: "finance_transactions",bookID: "book").count == 1)
    }
    @Test func literalDecisionNotesCannotFoldCanonicallyEquivalentUnicode() throws {
        let rootURL = FileManager.default.temporaryDirectory.appendingPathComponent("review-unicode-" + UUID().uuidString); defer { try? FileManager.default.removeItem(at: rootURL) }
        let s = AccountLedgerService(store: try AccountLedgerStore(url: rootURL.appendingPathComponent("ledger.sqlite"),owner: { "alice" })); let f = try fixture("csv-mapping-v1"); try seed(s,f)
        func choices(_ note: String) -> [ConnorJSONValue] { [.object(["rowIndex": .number(1),"action": .string("include"),"note": .string(note)])] }
        let nfc = try save(s,f,choices("é\n已核对"),"unicode"); #expect(throws: AccountLedgerError.self) { try save(s,f,choices("e\u{301}\n已核对"),"unicode") }; let nfd = try save(s,f,choices("e\u{301}\n已核对"),"unicode2"); #expect(nfc["reviewDigest"] != nfd["reviewDigest"])
        let row = records(try s.csvReviewPreview(bookID: "book",id: text(nfc,"id")),"rows")[0]; try s.store.acknowledge(collection: "finance_sources",id: text(row,"id"),revisionID: text(row,"revisionId")); var changed = row; changed["decisionNote"] = .string("e\u{301}\n已核对")
        #expect(throws: AccountLedgerError.self) { try s.store.applyRemote(collection: "finance_sources",id: text(row,"id"),value: changed,deleted: false,version: 2) }
    }
}
