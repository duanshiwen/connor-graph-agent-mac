import Foundation
import Testing
import ConnorGraphAgent
@testable import ConnorGraphAppSupport
// Source assertions only; no Apple compilation or test execution on this host.
@Suite("Ordinary savings goal management") struct AccountLedgerSavingsGoalServiceTests {
    typealias Record = [String: ConnorJSONValue]
    private func t(_ v: Record,_ k: String) -> String { AccountLedgerContract.text(v,k) }
    @Test func stableLifecycleFundingAndOperationIntent() throws {
        let rootURL = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent(); let fixture = try JSONDecoder().decode(Record.self,from: Data(contentsOf: rootURL.appendingPathComponent("docs/ledger-fixtures/budget-v1.json")))
        guard case let .object(book)? = fixture["book"],case let .array(accounts)? = fixture["accounts"],case let .array(transactions)? = fixture["transactions"] else { throw AccountLedgerError.invalid("fixture") }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("goal-service-" + UUID().uuidString); defer { try? FileManager.default.removeItem(at: directory) }; let store = try AccountLedgerStore(url: directory.appendingPathComponent("ledger.sqlite"),owner: { "alice" }); let service = AccountLedgerService(store: store)
        for (collection,values) in [("finance_books",[ConnorJSONValue.object(book)]),("finance_accounts",accounts),("finance_transactions",transactions)] { for item in values { guard case let .object(value) = item else { throw AccountLedgerError.invalid("fixture") }; try store.applyRemote(collection: collection,id: t(value,"id"),value: value,deleted: false,version: 1) } }
        let money = try store.list(collection: "finance_transactions",bookID: "book"); let root = try service.createSavingsGoal(bookID: "book",accountID: "cash",name: "旅行储备",currency: "CNY",targetMinor: "100000",dueDate: "2027-12-31",requestID: "service-goal"); let id = t(root,"id")
        #expect(try service.createSavingsGoal(bookID: "book",accountID: "cash",name: "旅行储备",currency: "CNY",targetMinor: "100000",dueDate: "2027-12-31",requestID: "service-goal") == root)
        #expect(throws: (any Error).self) { try service.createSavingsGoal(bookID: "book",accountID: "expense",name: "错误账户",currency: "CNY",targetMinor: "100000",dueDate: "2027-12-31",requestID: "wrong-goal-funding") }
        let updated = try service.updateSavingsGoal(bookID: "book",id: id,name: "旅行储备调整",targetMinor: "120000",dueDate: "2028-01-31",expectedRevisionID: t(root,"revisionId"),requestID: "update-goal")
        #expect(throws: (any Error).self) { try service.setSavingsGoalStatus(bookID: "book",id: id,status: "active",expectedRevisionID: t(root,"revisionId"),requestID: "update-goal") }
        let paused = try service.setSavingsGoalStatus(bookID: "book",id: id,status: "paused",expectedRevisionID: t(updated,"revisionId"),requestID: "pause-goal")
        #expect(throws: (any Error).self) { try service.updateSavingsGoal(bookID: "book",id: id,name: "旅行储备调整",targetMinor: "120000",dueDate: "2028-01-31",expectedRevisionID: t(updated,"revisionId"),requestID: "pause-goal") }
        let ended = try service.setSavingsGoalStatus(bookID: "book",id: id,status: "ended",expectedRevisionID: t(paused,"revisionId"),requestID: "end-goal")
        #expect(throws: (any Error).self) { try service.setSavingsGoalStatus(bookID: "book",id: id,status: "active",expectedRevisionID: t(ended,"revisionId"),requestID: "resume-ended-goal") }
        #expect(try service.savingsGoals(bookID: "book")["totalCount"] == .number(0)); #expect(try service.savingsGoals(bookID: "book",includeEnded: true)["totalCount"] == .number(1))
        var deleted = ended; deleted["parentRevisionId"] = ended["revisionId"]; deleted["revisionId"] = .string("deleted_service_goal"); try store.save(collection: "finance_plans",value: deleted,requestID: "delete-goal",deleted: true)
        #expect(try service.createSavingsGoal(bookID: "book",accountID: "cash",name: "旅行储备",currency: "CNY",targetMinor: "100000",dueDate: "2027-12-31",requestID: "service-goal") == root); #expect(try store.get(collection: "finance_plans",id: id) == nil); #expect(try store.list(collection: "finance_transactions",bookID: "book") == money)
    }
    @Test func requestNamesRemainLiteralUTF8() throws {
        let first = try AccountLedgerSavingsGoal.build(book: "book",account: "cash",name: "\u{00e9}",currency: "CNY",target: "100000",dueDate: "2027-12-31",request: "literal-goal"); let second = try AccountLedgerSavingsGoal.build(book: "book",account: "cash",name: "e\u{0301}",currency: "CNY",target: "100000",dueDate: "2027-12-31",request: "literal-goal"); let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]; #expect(try encoder.encode(first) != encoder.encode(second))
    }
}
