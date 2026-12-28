import Foundation
import Testing
import ConnorGraphAgent
@testable import ConnorGraphAppSupport

// Source/static checks only on this host; no Swift compiler, test or device execution.
@Suite("External source literal identity")
struct AccountLedgerExternalIdentityTests {
    typealias Record = [String: ConnorJSONValue]
    @Test func schemaAndParentDoNotCoerceJSONTypes() throws {
        let base: Record = ["schemaVersion": .number(2),"id": .string("account"),"bookId": .string("book"),"revisionId": .string("revision"),"name": .string("分类"),"accountType": .string("expense")]
        for parent in [ConnorJSONValue.null,.string(""),.string("parent")] { var valid = base; valid["parentRevisionId"] = parent; try AccountLedgerContract.validate(collection: "finance_accounts",value: valid) }
        for parent in [ConnorJSONValue.bool(false),.bool(true),.number(0),.number(1),.array([]),.object([:]),.array([.string("parent")])] { var bad = base; bad["parentRevisionId"] = parent; #expect(throws: (any Error).self) { try AccountLedgerContract.validate(collection: "finance_accounts",value: bad) } }
        var quoted = base; quoted["schemaVersion"] = .string("2"); #expect(throws: (any Error).self) { try AccountLedgerContract.validate(collection: "finance_accounts",value: quoted) }
    }
    private func text(_ v: Record,_ k: String) -> String { AccountLedgerContract.text(v,k) }
    private func fixture() throws -> Record { let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent(); return try JSONDecoder().decode(Record.self,from: Data(contentsOf: root.appendingPathComponent("docs/ledger-fixtures/external-identity-v1.json"))) }
    private func object(_ v: Record,_ k: String) throws -> Record { guard case let .object(r)? = v[k] else { throw AccountLedgerError.invalid("fixture object") }; return r }
    @Test func ordinaryQueryUsesCapturedContextAndNeverWrites() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("external-tool-" + UUID().uuidString); defer { try? FileManager.default.removeItem(at: url) }; let s = AccountLedgerService(store: try AccountLedgerStore(url: url.appendingPathComponent("a.sqlite"),owner: { "alice" })); let book = try s.createBook(name: "个人",currency: "CNY",timeZone: "UTC",requestID: "external-tool-book"); let query = AccountLedgerQueryTool(service: s); let registry = AgentToolRegistry(tools: [query]); var context = AgentToolExecutionContext(runID: "run",sessionID: "session",groupID: "default",userPrompt: "查这份账单来源",toolCallID: "call",policyEngine: AgentPolicyEngine(permissionMode: .allowAll)); context.runScopes = registry.captureRunScopes()
        let f = try fixture(); let identity = try object(f,"identity"); let input: Record = ["action": .string("external_identity"),"bookId": book["id"] ?? .null,"identity": .object(identity)]; let json = String(decoding: try JSONEncoder().encode(input),as: UTF8.self); let count = try s.store.syncRecords().count; let response = try await query.execute(arguments: AgentToolArguments(json: json),context: context); let result = try JSONDecoder().decode(Record.self,from: Data(response.contentText.utf8)); #expect(result["status"] == .string("unbound")); #expect(try s.store.syncRecords().count == count)
        var badIdentity = identity; badIdentity["externalTransactionId"] = .number(123); var bad = input; bad["identity"] = .object(badIdentity); let badJSON = String(decoding: try JSONEncoder().encode(bad),as: UTF8.self)
        do { _ = try await query.execute(arguments: AgentToolArguments(json: badJSON),context: context); Issue.record("numeric source ID accepted") } catch { }
        context.runScopes = [:]; do { _ = try await query.execute(arguments: AgentToolArguments(json: json),context: context); Issue.record("missing captured context accepted") } catch { }; #expect(try s.store.syncRecords().count == count)
    }
    @Test func lookupDistinguishesReservationsAndCurrentFinancialEvidence() throws {
        let f = try fixture(); let identity = try object(f,"identity"); let b = try object(f,"expectedRecord"); let tx: Record = ["id": .string("expense_tx"),"bookId": .string("book"),"revisionId": .string("expense_rev")]
        func read(_ binding: Record?, _ occupied: Bool, _ t: Record?, book: Bool = false, disputed: Bool = false, pending: Bool = false, compensated: Bool = false) throws -> Record { try AccountLedgerExternalIdentity.lookup(book: "book",identity: identity,binding: binding,occupied: occupied,transaction: t,bookConflict: book,identityConflict: disputed,transactionPending: pending,compensated: compensated) }
        func check(_ status: String, _ r: Record) { #expect(r["status"] == .string(status)); #expect(r["availableForBinding"] == .bool(status == "unbound")); #expect(r["currentTransactionValid"] == .bool(status == "bound")); #expect(r["postedTransactionCount"] == .number(0)) }
        check("unbound",try read(nil,false,nil)); check("reserved",try read(nil,true,nil)); check("pending",try read(nil,false,nil,book: true)); check("pending",try read(nil,false,nil,disputed: true)); check("pending",try read(b,true,nil)); check("bound",try read(b,true,tx)); check("pending",try read(b,true,tx,pending: true)); check("compensated",try read(b,true,tx,compensated: true)); var changed = tx; changed["revisionId"] = .string("later"); check("changed",try read(b,true,changed)); changed["voided"] = .bool(true); check("voided",try read(b,true,changed))
    }
    @Test func literalIdentityAndBindingMatchIndependentVector() throws {
        let f = try fixture(); let r = try object(f,"expectedRecord"); let identity = try object(f,"identity")
        #expect(try AccountLedgerExternalIdentity.key(book: "book",identity: identity) == text(r,"identityKey"))
        let actual = try AccountLedgerExternalIdentity.build(book: "book",identity: identity,transaction: "expense_tx",revision: "expense_rev",reason: text(r,"reason"),request: text(f,"requestId")); #expect(actual == r); try AccountLedgerContract.validate(collection: "finance_sources",value: r)
        if case let .array(variants)? = f["variants"] { for value in variants { if case let .object(v) = value { let i = try object(v,"identity"); #expect(try AccountLedgerExternalIdentity.key(book: "book",identity: i) == text(v,"expectedKey")) } } }
        #expect(try AccountLedgerExternalIdentity.key(book: "other",identity: identity) == text(f,"otherBookKey"))
        var clean = r; clean["parentRevisionId"] = r["revisionId"]; clean["revisionId"] = .string("clean_selection"); try AccountLedgerContract.validate(collection: "finance_sources",value: clean)
        for field in ["platform","sourceAccount","externalTransactionId","eventType","identityKey","transactionId","transactionRevisionId","reason","creationKey","requestDigest","kind"] { var bad = r; bad[field] = .string("changed"); #expect(throws: (any Error).self) { try AccountLedgerContract.validate(collection: "finance_sources",value: bad) } }
        #expect(throws: (any Error).self) { try AccountLedgerExternalIdentity.checkWrite(collection: "finance_sources",value: r,old: nil) }
        for field in ["platform","sourceAccount","externalTransactionId","eventType"] { for value in [ConnorJSONValue.string(""),.string(" "),.string("a\nb"),.number(123),.null,.bool(false),.array([]),.object([:])] { var bad = identity; bad[field] = value; #expect(throws: (any Error).self) { try AccountLedgerExternalIdentity.key(book: "book",identity: bad) } } }
    }
}
