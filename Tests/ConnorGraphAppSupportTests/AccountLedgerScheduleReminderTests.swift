import Foundation
import Testing
import ConnorGraphAgent
@testable import ConnorGraphAppSupport
// Source assertions only. Not compiled or executed on this host.
@Suite("Ordinary reminder ownership") struct AccountLedgerScheduleReminderTests {
    @Test func independentOwnershipHandoverAndStrictTypes() throws {
        typealias Record = [String: ConnorJSONValue]
        let rootURL = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent(); let f = try JSONDecoder().decode(Record.self,from: Data(contentsOf: rootURL.appendingPathComponent("docs/ledger-fixtures/schedule-reminder-v1.json"))); guard case let .object(p)? = f["plan"] else { throw AccountLedgerError.invalid("fixture") }
        let root = try AccountLedgerScheduleReminder.build(plan: p,device: "device_windows",enabled: true,catchUpDays: 7,request: "enable-schedule-reminder"); #expect(f["expectedReminder"] == .object(root)); try AccountLedgerContract.validate(collection: "finance_plans",value: root); #expect(!AccountLedgerSchedule.isSchedule(collection: "finance_plans",value: root))
        let next = try AccountLedgerScheduleReminder.build(plan: p,device: "device_android",enabled: false,catchUpDays: 0,request: "handover-reminder",previous: root); #expect(next["id"] == root["id"]); #expect(next["reminderRevisionId"] == root["reminderRevisionId"]); try AccountLedgerScheduleReminder.checkWrite(collection: "finance_plans",value: next,old: root)
        for (key,value) in [("enabled",ConnorJSONValue.string("false")),("enabled",.null),("catchUpDays",.string("7")),("catchUpDays",.number(366)),("deviceId",.string("")),("reminderVersion",.string("1")),("unknown",.bool(true)),("kind",.string("schedule"))] { var bad = root; bad[key] = value; #expect(throws: (any Error).self) { try AccountLedgerContract.validate(collection: "finance_plans",value: bad) } }
    }
}
