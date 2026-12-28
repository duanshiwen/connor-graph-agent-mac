import Foundation
import SQLite3
import Testing
import ConnorGraphAgent
@testable import ConnorGraphAppSupport

// Source/static checks only on this host; no Swift compiler, test or device execution.
@Suite("Atomic external source bindings")
struct AccountLedgerExternalBindingTests {
    typealias Record = [String: ConnorJSONValue]
    private func text(_ v: Record,_ k: String) -> String { AccountLedgerContract.text(v,k) }
    private func fixture(_ name: String = "external-identity-v1") throws -> Record { let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent(); return try JSONDecoder().decode(Record.self,from: Data(contentsOf: root.appendingPathComponent("docs/ledger-fixtures/" + name + ".json"))) }
    private func object(_ v: Record,_ k: String) throws -> Record { guard case let .object(r)? = v[k] else { throw AccountLedgerError.invalid("fixture object") }; return r }
    private func rows(_ v: Record,_ k: String) -> [Record] { guard case let .array(items)? = v[k] else { return [] }; return items.compactMap { if case let .object(r) = $0 { return r }; return nil } }
    private func prepare(_ url: URL) throws -> (AccountLedgerService,String,Record) { let s = AccountLedgerService(store: try AccountLedgerStore(url: url,owner: { "alice" })); let book = try s.createBook(name: "个人",currency: "CNY",timeZone: "UTC",requestID: "book"); let id = text(book,"id"); let accounts = try s.store.list(collection: "finance_accounts",bookID: id); let cash = try #require(accounts.first { text($0,"accountType") == "asset" }); let expense = try #require(accounts.first { text($0,"accountType") == "expense" }); let tx = try s.record(bookID: id,kind: "expense",amount: "1",from: text(cash,"id"),to: text(expense,"id"),date: "2026-01-02",note: "消费",requestID: "expense"); return (s,id,tx) }
    private func exec(_ url: URL,_ sql: String) throws { var db: OpaquePointer?; guard sqlite3_open(url.path,&db) == SQLITE_OK else { sqlite3_close(db); throw AccountLedgerError.invalid("test database") }; defer { sqlite3_close(db) }; guard sqlite3_exec(db,sql,nil,nil,nil) == SQLITE_OK else { throw AccountLedgerError.invalid("test SQL failed") } }
    @Test func multipleSourcesKeepOneAmountAndOriginalLiteralRetryReceipt() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("external-bind-" + UUID().uuidString); defer { try? FileManager.default.removeItem(at: root) }; let (s,book,tx) = try prepare(root.appendingPathComponent("a.sqlite")); let f = try fixture(); let identity = try object(f,"identity"); let summary = try s.summary(bookID: book,from: "2026-01-01",toExclusive: "2026-02-01"); let history = try s.store.history(collection: "finance_transactions",id: text(tx,"id")); let count = try s.store.syncRecords().count
        let first = try s.bindExternalIdentity(bookID: book,identity: identity,transactionID: text(tx,"id"),expectedRevisionID: text(tx,"revisionId"),reason: "核对来源é",requestID: "bind"); #expect(try s.store.syncRecords().count == count + 1); #expect(try s.summary(bookID: book,from: "2026-01-01",toExclusive: "2026-02-01") == summary); #expect(try s.store.history(collection: "finance_transactions",id: text(tx,"id")) == history)
        #expect(try s.bindExternalIdentity(bookID: book,identity: identity,transactionID: text(tx,"id"),expectedRevisionID: text(tx,"revisionId"),reason: "核对来源é",requestID: "bind") == first)
        #expect(throws: (any Error).self) { try s.bindExternalIdentity(bookID: book,identity: identity,transactionID: text(tx,"id"),expectedRevisionID: text(tx,"revisionId"),reason: "核对来源e\u{301}",requestID: "bind") }
        #expect(throws: (any Error).self) { try s.bindExternalIdentity(bookID: book,identity: identity,transactionID: text(tx,"id"),expectedRevisionID: text(tx,"revisionId"),reason: "核对来源é",requestID: "another-request") }
        let variant = try #require(rows(f,"variants").first); _ = try s.bindExternalIdentity(bookID: book,identity: object(variant,"identity"),transactionID: text(tx,"id"),expectedRevisionID: text(tx,"revisionId"),reason: "核对银行来源",requestID: "bank-source"); #expect(try s.summary(bookID: book,from: "2026-01-01",toExclusive: "2026-02-01") == summary)
        try s.void(id: text(tx,"id"),expectedRevision: text(tx,"revisionId"),requestID: "void-target"); let saved = try s.store.syncRecords().count; #expect(try s.bindExternalIdentity(bookID: book,identity: identity,transactionID: text(tx,"id"),expectedRevisionID: text(tx,"revisionId"),reason: "核对来源é",requestID: "bind") == first); #expect(try s.store.syncRecords().count == saved)
    }
    @Test func lateRevisionAndOutboxFailuresLeaveNoSourceAndPermitCleanRetry() throws {
        for kind in ["revision","outbox"] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("external-fail-" + UUID().uuidString); defer { try? FileManager.default.removeItem(at: root) }; let url = root.appendingPathComponent("a.sqlite"); let (s,book,tx) = try prepare(url); let identity = try object(fixture(),"identity"); let plan = try AccountLedgerExternalIdentity.build(book: book,identity: identity,transaction: text(tx,"id"),revision: text(tx,"revisionId"),reason: "核对来源",request: "late-bind"); let id = text(plan,"id"); let revision = text(plan,"revisionId")
            if kind == "revision" { try exec(url,"INSERT INTO revisions(owner,revision_id,collection,id,payload) VALUES('alice','" + revision + "','finance_sources','reserved_revision','{}')") } else { try exec(url,"INSERT INTO outbox(owner,collection,id,revision_id,request_id,deleted) VALUES('alice','finance_sources','" + id + "','reserved_revision','reserved_request',0)") }
            #expect(throws: (any Error).self) { try s.bindExternalIdentity(bookID: book,identity: identity,transactionID: text(tx,"id"),expectedRevisionID: text(tx,"revisionId"),reason: "核对来源",requestID: "late-bind") }; #expect(try s.store.get(collection: "finance_sources",id: id) == nil); #expect(try s.store.history(collection: "finance_sources",id: id).isEmpty)
            if kind == "revision" { try exec(url,"DELETE FROM revisions WHERE owner='alice' AND revision_id='" + revision + "'") } else { try exec(url,"DELETE FROM outbox WHERE owner='alice' AND collection='finance_sources' AND id='" + id + "'") }
            let saved = try s.bindExternalIdentity(bookID: book,identity: identity,transactionID: text(tx,"id"),expectedRevisionID: text(tx,"revisionId"),reason: "核对来源",requestID: "late-bind"); #expect(try s.store.get(collection: "finance_sources",id: id) == saved); #expect(try s.store.history(collection: "finance_sources",id: id).count == 1)
        }
    }
}
