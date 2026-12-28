import Foundation
import Testing
import ConnorGraphAgent
@testable import ConnorGraphAppSupport

// Test sources only on this Windows host; no Swift test or device execution.
@Suite("CSV source identity preview")
struct AccountLedgerCSVIdentityMappingTests {
    typealias Record = [String: ConnorJSONValue]
    private func text(_ v: Record,_ k: String) -> String { AccountLedgerContract.text(v,k) }
    private func fixture() throws -> Record { let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent(); return try JSONDecoder().decode(Record.self,from: Data(contentsOf: root.appendingPathComponent("docs/ledger-fixtures/csv-identity-mapping-v1.json"))) }
    private func object(_ v: Record,_ k: String) throws -> Record { guard case let .object(r)? = v[k] else { throw AccountLedgerError.invalid("fixture object") }; return r }
    private func rows(_ v: Record,_ k: String) throws -> [Record] { guard case let .array(values)? = v[k] else { throw AccountLedgerError.invalid("fixture rows") }; return try values.map { guard case let .object(r) = $0 else { throw AccountLedgerError.invalid("fixture row") }; return r } }
    private func seed(_ s: AccountLedgerService,_ f: Record) throws {
        let collections: [(String,[Record])] = [("finance_books",[try object(f,"book")]),("finance_accounts",try rows(f,"accounts")),("finance_transactions",try rows(f,"transactions")),("finance_batches",[try object(f,"draft"),try object(f,"review")]),("finance_sources",try rows(f,"rawSources") + rows(f,"reviewMembers") + rows(f,"identityBindings"))]
        for (collection,values) in collections { for value in values { _ = try s.store.applyRemote(collection: collection,id: text(value,"id"),value: value,deleted: false,version: 1) } }
    }
    @Test func ordinaryQueryRequiresCapturedContextWithoutWriting() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("identity-tool-" + UUID().uuidString); defer { try? FileManager.default.removeItem(at: url) }; let s = AccountLedgerService(store: try AccountLedgerStore(url: url.appendingPathComponent("a.sqlite"),owner: { "alice" })); let f = try fixture(); try seed(s,f); let query = AccountLedgerQueryTool(service: s); let registry = AgentToolRegistry(tools: [query]); var context = AgentToolExecutionContext(runID: "run",sessionID: "session",groupID: "default",userPrompt: "预览已有账单来源映射",toolCallID: "call",policyEngine: AgentPolicyEngine(permissionMode: .allowAll)); context.runScopes = registry.captureRunScopes()
        let review = try object(f,"review"); let input: Record = ["action": .string("preview_csv_identity_mapping"),"bookId": .string("book"),"id": review["id"] ?? .null,"identityMapping": f["mapping"] ?? .null]; let before = try s.store.syncRecords().count; let json = String(decoding: try JSONEncoder().encode(input),as: UTF8.self); let response = try await query.execute(arguments: AgentToolArguments(json: json),context: context); let value = try JSONDecoder().decode(Record.self,from: Data(response.contentText.utf8)); #expect(value["basis"] == f["expectedBasis"]); #expect(value["postedTransactionCount"] == .number(0))
        for invalid in [ConnorJSONValue.string("3"),.number(4),.null,.object([:])] { var mapping = try object(f,"mapping"); mapping["transactionIdColumn"] = invalid; var bad = input; bad["identityMapping"] = .object(mapping); let raw = String(decoding: try JSONEncoder().encode(bad),as: UTF8.self); await #expect(throws: (any Error).self) { try await query.execute(arguments: AgentToolArguments(json: raw),context: context) } }
        context.runScopes = [:]; await #expect(throws: (any Error).self) { try await query.execute(arguments: AgentToolArguments(json: json),context: context) }; #expect(try s.store.syncRecords().count == before)
    }
    @Test func independentGoldenPreviewAndPaginationDoNotWrite() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("identity-preview-" + UUID().uuidString); defer { try? FileManager.default.removeItem(at: url) }; let s = AccountLedgerService(store: try AccountLedgerStore(url: url.appendingPathComponent("a.sqlite"),owner: { "alice" })); let f = try fixture(); try seed(s,f); let review = try object(f,"review"); let mapping = try object(f,"mapping"); let before = try s.store.syncRecords()
        let p = try s.previewCSVIdentityMapping(bookID: "book",reviewID: text(review,"id"),mapping: mapping); #expect(p["basis"] == f["expectedBasis"]); #expect(p["identityCounts"] == f["expectedCounts"]); #expect(p["rows"] == f["expectedRows"]); #expect(p["readyForIdentityPlan"] == .bool(true)); #expect(p["postedTransactionCount"] == .number(0))
        let page = try s.previewCSVIdentityMapping(bookID: "book",reviewID: text(review,"id"),mapping: mapping,offset: 1,limit: 1); #expect(page["basis"] == p["basis"]); #expect(page["identityCounts"] == p["identityCounts"]); #expect(try rows(page,"rows").first?["dateVariant"] == .bool(true)); #expect(try s.store.syncRecords().count == before.count)
        let fifth = try rows(p,"rows")[4]; let reserved = try AccountLedgerExternalIdentity.build(book: "book",identity: object(fifth,"identity"),transaction: "tx",revision: "tx_revision",reason: "历史身份",request: "reserved-fifth"); _ = try s.store.applyRemote(collection: "finance_sources",id: text(reserved,"id"),value: reserved,deleted: true,version: 1)
        let occupied = try s.previewCSVIdentityMapping(bookID: "book",reviewID: text(review,"id"),mapping: mapping); #expect(try rows(occupied,"rows")[4]["reason"] == .string("identity_reserved")); #expect(occupied["basis"] != p["basis"])
        var target = try rows(f,"transactions")[1]; target["parentRevisionId"] = target["revisionId"]; target["revisionId"] = .string("changed_other"); target["note"] = .string("后来更正"); _ = try s.store.applyRemote(collection: "finance_transactions",id: text(target,"id"),value: target,deleted: false,version: 2)
        let changed = try s.previewCSVIdentityMapping(bookID: "book",reviewID: text(review,"id"),mapping: mapping); #expect(try rows(changed,"rows")[1]["reason"] == .string("identity_changed")); #expect(changed["readyForIdentityPlan"] == .bool(false))
    }
    @Test func invalidMappingColumnsCannotBeCoerced() throws { let f = try fixture(); let base = try object(f,"mapping"); for value in [ConnorJSONValue.string("3"),.number(3.5),.number(-1),.number(4),.null,.object([:])] { var mapping = base; mapping["transactionIdColumn"] = value; #expect(throws: (any Error).self) { try AccountLedgerCSVIdentityMapping.mapping(book: "book",value: mapping,columns: 4) } } }
}
