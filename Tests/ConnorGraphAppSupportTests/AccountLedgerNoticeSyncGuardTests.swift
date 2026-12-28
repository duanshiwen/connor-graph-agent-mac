import Foundation
import Testing
import ConnorGraphAgent
@testable import ConnorGraphAppSupport
// Source assertions only; not compiled or executed on this host.
@Suite("Finance notification routing state") struct AccountLedgerNoticeSyncGuardTests {
    typealias Record = [String: ConnorJSONValue]
    @Test func noticeConflictMustAdoptCurrentStateBeforeExplicitRetry() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let fixture = try JSONDecoder().decode(Record.self,from: Data(contentsOf: root.appendingPathComponent("docs/ledger-fixtures/notice-sync-guard-v1.json")))
        guard case let .array(cases)? = fixture["cases"], case let .object(first) = cases[0], case let .object(second) = cases[1], case let .object(reserved)? = first["notice"], case let .object(attempted)? = second["notice"] else { throw AccountLedgerError.invalid("fixture") }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("notice-conflict-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try AccountLedgerStore(url: directory.appendingPathComponent("ledger.sqlite"),owner: { "alice" })
        let budget = try JSONDecoder().decode(Record.self,from: Data(contentsOf: root.appendingPathComponent("docs/ledger-fixtures/budget-v1.json")))
        guard case let .object(book)? = budget["book"] else { throw AccountLedgerError.invalid("fixture") }
        try store.applyRemote(collection: "finance_books",id: "book",value: book,deleted: false,version: 1)
        let id = AccountLedgerContract.text(reserved,"id")
        try store.save(collection: "finance_plans",value: reserved,requestID: "reserve-before-conflict")
        try store.applyRemote(collection: "finance_plans",id: id,value: attempted,deleted: false,version: 2)
        #expect(throws: (any Error).self) { try store.resolve(collection: "finance_plans",id: id,expectedVersion: 2,keepLocal: true,requestID: "keep-local-notice") }
        #expect(try store.get(collection: "finance_plans",id: id) == reserved)
        try store.resolve(collection: "finance_plans",id: id,expectedVersion: 2,keepLocal: false,requestID: "adopt-current-notice")
        #expect(try store.get(collection: "finance_plans",id: id) == attempted)
    }
    @Test func commonVectorsSurviveOrdinaryEnvelopeAndWireCoding() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let fixture = try JSONDecoder().decode(Record.self,from: Data(contentsOf: root.appendingPathComponent("docs/ledger-fixtures/notice-sync-guard-v1.json")))
        guard case let .array(cases)? = fixture["cases"], case let .string(id)? = fixture["recordId"] else { throw AccountLedgerError.invalid("fixture") }
        let cipher = try AccountSyncPayloadCipher(keyData: Data(repeating: 7,count: 32))
        for item in cases {
            guard case let .object(test) = item, let clear = test["notice"], case let .object(expected)? = test["expectedGuard"] else { throw AccountLedgerError.invalid("fixture") }
            let header = try AccountLedgerNoticeSyncGuard.build(collection: "finance_plans",id: id,clear: clear)
            #expect(header == expected)
            var outgoing = try ConnorSyncChange(collection: "finance_plans",recordId: id,payload: cipher.encrypt(clear,collection: "finance_plans",recordID: id))
            outgoing.ledgerNotice = header
            let incoming = try JSONDecoder().decode(ConnorSyncChange.self,from: JSONEncoder().encode(outgoing))
            let decrypted = try cipher.decrypt(incoming.payload,collection: incoming.collection,recordID: incoming.recordId)
            try AccountLedgerNoticeSyncGuard.validateReceived(collection: incoming.collection,id: incoming.recordId,clear: decrypted.payload,header: incoming.ledgerNotice)
            #expect(throws: (any Error).self) { try AccountLedgerNoticeSyncGuard.validateReceived(collection: "finance_plans",id: id,clear: clear,header: nil) }
            for (key,value) in [("unexpected",ConnorJSONValue.bool(true)),("attemptNo",.string("0")),("state",.string("failed"))] {
                var bad = expected; bad[key] = value
                #expect(throws: (any Error).self) { try AccountLedgerNoticeSyncGuard.validateReceived(collection: "finance_plans",id: id,clear: clear,header: bad) }
            }
            #expect(header?["bookId"] == nil); #expect(header?["dueDate"] == nil)
        }
    }
}
