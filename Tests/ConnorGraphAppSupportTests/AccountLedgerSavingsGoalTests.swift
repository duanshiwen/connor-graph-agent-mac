import Foundation
import Testing
import ConnorGraphAgent
@testable import ConnorGraphAppSupport
// Source assertions only; not compiled or executed on this host.
@Suite("Ordinary savings goal metadata") struct AccountLedgerSavingsGoalTests {
    typealias Record = [String: ConnorJSONValue]
    private func fixture() throws -> Record { let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent(); return try JSONDecoder().decode(Record.self,from: Data(contentsOf: root.appendingPathComponent("docs/ledger-fixtures/savings-goal-v1.json"))) }
    @Test func independentIdentityAndStrictFields() throws {
        let f = try fixture(); let goal = try AccountLedgerSavingsGoal.build(book: "book",account: "cash",name: "旅行储备",currency: "CNY",target: "100000",dueDate: "2027-12-31",request: AccountLedgerContract.text(f,"requestId")); #expect(f["expectedGoal"] == .object(goal)); try AccountLedgerContract.validate(collection: "finance_plans",value: goal)
        for (key,value) in [("goalVersion",ConnorJSONValue.string("1")),("goalVersion",.bool(true)),("name",.string(" ")),("name",.string("坏\n名")),("currency",.string("cny")),("targetMinor",.string("0")),("targetMinor",.string("-1")),("targetMinor",.string("01")),("targetMinor",.string("9223372036854775808")),("dueDate",.string("2027-02-29")),("dueDate",.string("10000-01-01")),("parentRevisionId",.null),("status",.string("funded")),("kind",.string("budget")),("unknown",.bool(true))] { var bad = goal; bad[key] = value; #expect(throws: (any Error).self) { try AccountLedgerContract.validate(collection: "finance_plans",value: bad) } }
        var ended = goal; ended["parentRevisionId"] = goal["revisionId"]; ended["revisionId"] = .string("ended_goal"); ended["status"] = .string("ended"); try AccountLedgerSavingsGoal.checkWrite(collection: "finance_plans",value: ended,old: goal)
        for (key,value) in [("status","active"),("accountId","another_cash"),("currency","USD")] { var invalid = ended; invalid["parentRevisionId"] = ended["revisionId"]; invalid["revisionId"] = .string("invalid_goal"); invalid[key] = .string(value); #expect(throws: (any Error).self) { try AccountLedgerSavingsGoal.checkWrite(collection: "finance_plans",value: invalid,old: ended) } }
    }
}
