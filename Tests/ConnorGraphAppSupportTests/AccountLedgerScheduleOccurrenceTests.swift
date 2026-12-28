import Foundation
import Testing
import ConnorGraphAgent
@testable import ConnorGraphAppSupport
// Source assertions only; not compiled or executed on this host.
@Suite("Schedule occurrence identity") struct AccountLedgerScheduleOccurrenceTests {
    @Test func stableDateIdentityAndStrictMetadata() throws {
        typealias Record = [String: ConnorJSONValue]
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let f = try JSONDecoder().decode(Record.self,from: Data(contentsOf: root.appendingPathComponent("docs/ledger-fixtures/schedule-occurrence-v1.json")))
        guard case let .object(plan)? = f["plan"] else { throw AccountLedgerError.invalid("fixture") }
        let v = try AccountLedgerScheduleOccurrence.build(plan: plan,date: "2026-01-31",state: "skipped",reason: "本期跳过",links: [],request: "skip-january")
        #expect(f["expectedOccurrence"] == .object(v)); try AccountLedgerContract.validate(collection: "finance_plans",value: v)
        #expect(!AccountLedgerSchedule.isSchedule(collection: "finance_plans",value: v))
        var changed = plan; changed["parentRevisionId"] = plan["revisionId"]; changed["revisionId"] = .string("updated_plan_revision")
        let next = try AccountLedgerScheduleOccurrence.build(plan: changed,date: "2026-01-31",state: "pending",reason: "取消本期跳过",links: [],request: "unskip-january",previous: v)
        #expect(next["id"] == v["id"]); #expect(next["occurrenceRevisionId"] == v["occurrenceRevisionId"]); #expect(next["planRevisionId"] == changed["revisionId"])
        try AccountLedgerScheduleOccurrence.checkWrite(collection: "finance_plans",value: next,old: v)
        for (key,value) in [("occurrenceVersion",ConnorJSONValue.string("1")),("state",.string("paid")),("reason",.null),("unknown",.bool(true))] {
            var bad = v; bad[key] = value
            #expect(throws: (any Error).self) { try AccountLedgerContract.validate(collection: "finance_plans",value: bad) }
        }
        #expect(throws: (any Error).self) { try AccountLedgerScheduleOccurrence.build(plan: plan,date: "2026-02-27",state: "skipped",reason: "跳过",links: [],request: "not-due") }
    }
}
