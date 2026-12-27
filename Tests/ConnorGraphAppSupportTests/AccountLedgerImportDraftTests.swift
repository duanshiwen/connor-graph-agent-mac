import Foundation
import Testing
import ConnorGraphAgent
@testable import ConnorGraphAppSupport

// Static source checks only here; these Swift/SQLite tests have not been executed.
@Suite("Raw account import drafts")
struct AccountLedgerImportDraftTests {
    private let content = "date,note,amount\r\n2026-01-01,\"咖啡\r\n双份\",38.00\r\n\r\n2026-01-02, =1+1 ,0.01\r\n"
    private func text(_ value: [String: ConnorJSONValue], _ key: String) -> String { AccountLedgerContract.text(value,key) }
    private func sourceRows(_ value: [String: ConnorJSONValue]) -> [[String: ConnorJSONValue]] { guard case let .array(rows)? = value["rows"] else { return [] }; return rows.compactMap { if case let .object(row) = $0 { return row }; return nil } }
    @Test func rawDraftPreservesRowsAndDoesNotPostMoney() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ledger-draft-" + UUID().uuidString); defer { try? FileManager.default.removeItem(at: root) }
        let s = AccountLedgerService(store: try AccountLedgerStore(url: root.appendingPathComponent("ledger.sqlite"),owner: { "alice" }))
        let book = text(try s.createBook(name: "个人",currency: "CNY",timeZone: "Asia/Shanghai",requestID: "book"),"id"); let before = try s.summary(bookID: book,from: "2026-01-01",toExclusive: "2026-02-01")
        let draft = try s.stageCSVDraft(bookID: book,sourceName: "收支.csv",content: content,delimiter: ",",requestID: "draft"); let id = text(draft,"id")
        #expect(try s.stageCSVDraft(bookID: book,sourceName: "收支.csv",content: content,delimiter: ",",requestID: "draft") == draft); #expect(try s.store.history(collection: "finance_batches",id: id).count == 1); #expect(draft["originalAvailability"] == .string("not_saved"))
        let preview = try s.importDraftPreview(bookID: book,id: id,offset: 0,limit: 2); let rows = sourceRows(preview)
        #expect(preview["readyForMapping"] == .bool(true)); #expect(preview["receivedRowCount"] == .number(3)); #expect(preview["missingRowCount"] == .number(0)); #expect(preview["errorRowCount"] == .number(1)); #expect(preview["hasMore"] == .bool(true))
        #expect(try AccountLedgerImportDraft.strings(rows[0],"cells")[1] == "咖啡\r\n双份"); #expect(rows[1]["startLine"] == .number(4)); #expect(rows[1]["parseError"] == .string("column_count"))
        #expect(try s.store.list(collection: "finance_transactions",bookID: book).isEmpty); #expect(try s.summary(bookID: book,from: "2026-01-01",toExclusive: "2026-02-01") == before)
        #expect(throws: AccountLedgerError.self) { try s.stageCSVDraft(bookID: book,sourceName: "改名.csv",content: content,delimiter: ",",requestID: "draft") }
        #expect(throws: AccountLedgerError.self) { try s.stageCSVDraft(bookID: book,sourceName: "收支.csv",content: content + "changed",delimiter: ",",requestID: "draft") }
    }
    @Test func outOfOrderSourceSyncShowsMissingRowsAndConflicts() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ledger-draft-sync-" + UUID().uuidString); defer { try? FileManager.default.removeItem(at: root) }
        let a = AccountLedgerService(store: try AccountLedgerStore(url: root.appendingPathComponent("a.sqlite"),owner: { "alice" })); let b = AccountLedgerService(store: try AccountLedgerStore(url: root.appendingPathComponent("b.sqlite"),owner: { "alice" }))
        let book = text(try a.createBook(name: "个人",currency: "CNY",timeZone: "Asia/Shanghai",requestID: "book"),"id")
        for row in try a.store.syncRecords() { try b.store.applyRemote(collection: row.collection,id: row.id,value: row.value,deleted: row.deleted,version: 1); try a.store.acknowledge(collection: row.collection,id: row.id,revisionID: row.revisionID) }
        let draft = try a.stageCSVDraft(bookID: book,sourceName: "收支.csv",content: content,delimiter: ",",requestID: "draft"); let id = text(draft,"id")
        try b.store.applyRemote(collection: "finance_batches",id: id,value: draft,deleted: false,version: 2)
        let pending = try b.importDraftPreview(bookID: book,id: id); #expect(pending["readyForMapping"] == .bool(false)); #expect(pending["missingRowCount"] == .number(3)); #expect(sourceRows(pending).isEmpty)
        for row in try a.store.list(collection: "finance_sources",bookID: book).reversed() { try b.store.applyRemote(collection: "finance_sources",id: text(row,"id"),value: row,deleted: false,version: 2) }
        #expect(try b.importDraftPreview(bookID: book,id: id)["readyForMapping"] == .bool(true)); #expect(try b.summary(bookID: book,from: "2026-01-01",toExclusive: "2026-02-01")["netAssetsMinor"] == .string("0"))
        var changed = draft; changed["revisionId"] = .string("remote-draft"); changed["sourceName"] = .string("另一名称.csv"); try a.store.applyRemote(collection: "finance_batches",id: id,value: changed,deleted: false,version: 3)
        #expect(try a.importDraftPreview(bookID: book,id: id)["readyForMapping"] == .bool(false))
    }
    @Test func invalidOversizedOrChangedRawSourcesCannotLeavePartialDrafts() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ledger-draft-invalid-" + UUID().uuidString); defer { try? FileManager.default.removeItem(at: root) }
        let s = AccountLedgerService(store: try AccountLedgerStore(url: root.appendingPathComponent("ledger.sqlite"),owner: { "alice" })); let book = text(try s.createBook(name: "个人",currency: "CNY",timeZone: "Asia/Shanghai",requestID: "book"),"id")
        #expect(throws: AccountLedgerError.self) { try s.stageCSVDraft(bookID: book,sourceName: "bad.csv",content: "a\n\"missing",delimiter: ",",requestID: "bad") }
        #expect(throws: AccountLedgerError.self) { try s.stageCSVDraft(bookID: book,sourceName: "/local/file.csv",content: "a\nx",delimiter: ",",requestID: "path") }
        #expect(throws: AccountLedgerError.self) { try s.stageCSVDraft(bookID: book,sourceName: "wide.csv",content: "a,b\n" + String(repeating: "x",count: 65536) + "," + String(repeating: "y",count: 65536),delimiter: ",",requestID: "wide") }
        #expect(try s.store.list(collection: "finance_batches",bookID: book).isEmpty); #expect(try s.store.list(collection: "finance_sources",bookID: book).isEmpty)
        #expect(throws: AccountLedgerError.self) { try s.store.transaction { try s.stageCSVDraft(bookID: book,sourceName: "收支.csv",content: content,delimiter: ",",requestID: "rollback"); throw AccountLedgerError.invalid("失败") } }
        #expect(try s.store.list(collection: "finance_batches",bookID: book).isEmpty); #expect(try s.store.list(collection: "finance_sources",bookID: book).isEmpty)
        let draft = try s.stageCSVDraft(bookID: book,sourceName: "正常.csv",content: "a,b\nx,y",delimiter: ",",requestID: "ok"); let row = try #require(s.store.list(collection: "finance_sources",bookID: book).first)
        for (collection,original) in [("finance_batches",draft),("finance_sources",row)] { var changed = original; changed["parentRevisionId"] = original["revisionId"]; changed["revisionId"] = .string("changed"); #expect(throws: AccountLedgerError.self) { try s.store.save(collection: collection,value: changed,requestID: "alter-" + collection) } }
    }
    @Test func rawSourceRevisionIdentityAndFilenameRetriesRetainLiteralUtf8() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ledger-draft-unicode-" + UUID().uuidString); defer { try? FileManager.default.removeItem(at: root) }
        let s = AccountLedgerService(store: try AccountLedgerStore(url: root.appendingPathComponent("ledger.sqlite"),owner: { "alice" })); let book = text(try s.createBook(name: "个人",currency: "CNY",timeZone: "Asia/Shanghai",requestID: "book"),"id")
        try s.stageCSVDraft(bookID: book,sourceName: "é.csv",content: "note\né",delimiter: ",",requestID: "unicode")
        #expect(throws: AccountLedgerError.self) { try s.stageCSVDraft(bookID: book,sourceName: "e\u{301}.csv",content: "note\né",delimiter: ",",requestID: "unicode") }
        let row = try #require(s.store.list(collection: "finance_sources",bookID: book).first); let id = text(row,"id"); try s.store.acknowledge(collection: "finance_sources",id: id,revisionID: text(row,"revisionId"))
        var changed = row; changed["cells"] = .array([.string("e\u{301}")])
        #expect(throws: AccountLedgerError.self) { try s.store.applyRemote(collection: "finance_sources",id: id,value: changed,deleted: false,version: 2) }
        let saved = try #require(s.store.get(collection: "finance_sources",id: id)); #expect(try AccountLedgerImportDraft.strings(saved,"cells").map { Data($0.utf8) } == [Data("é".utf8)])
    }
}
