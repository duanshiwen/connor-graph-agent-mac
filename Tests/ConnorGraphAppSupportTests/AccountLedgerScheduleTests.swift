import Foundation
import Testing
import ConnorGraphAgent
@testable import ConnorGraphAppSupport
// Source assertions only; no Swift compilation or test execution on this host.
@Suite("Ordinary schedule metadata") struct AccountLedgerScheduleTests {
    @Test func independentPlanAndBoundedPreview() throws {
        typealias Record = [String: ConnorJSONValue]
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent(); let f = try JSONDecoder().decode(Record.self,from: Data(contentsOf: root.appendingPathComponent("docs/ledger-fixtures/schedule-v1.json")))
        let plan = try AccountLedgerSchedule.build(book: "book",name: "月末订阅",currency: "CNY",type: "subscription",fromAccount: "cash",toAccount: "expense",start: "2026-01-31",until: "2026-05-01",anchor: 31,months: 1,lead: 3,expected: "5000",request: "schedule-calendar"); #expect(f["expectedPlan"] == .object(plan)); try AccountLedgerContract.validate(collection: "finance_plans",value: plan)
        let preview = try AccountLedgerSchedule.preview(plan,from: "2026-01-01",to: "2027-01-01"); #expect(preview["totalCount"] == .number(4)); #expect(preview["postedTransactionCount"] == .number(0)); let after = try AccountLedgerSchedule.preview(plan,from: "2026-06-01",to: "2027-01-01"); #expect(after["totalCount"] == .number(0)); var unlimited = plan; unlimited["untilExclusive"] = .string("10000-01-01"); #expect(try AccountLedgerSchedule.preview(unlimited,from: "2026-01-01",to: "2026-03-01")["totalCount"] == .number(2))
        var paused = plan; paused["status"] = .string("paused"); paused["parentRevisionId"] = plan["revisionId"]; paused["revisionId"] = .string("paused_schedule"); #expect(try AccountLedgerSchedule.preview(paused,from: "2026-01-01",to: "2027-01-01")["trackingActive"] == .bool(false))
        for (key,value) in [("leadDays",ConnorJSONValue.string("3")),("status",.string("paid")),("name",.null),("unknown",.bool(true))] { var bad = plan; bad[key] = value; #expect(throws: (any Error).self) { try AccountLedgerContract.validate(collection: "finance_plans",value: bad) } }
    }
}
