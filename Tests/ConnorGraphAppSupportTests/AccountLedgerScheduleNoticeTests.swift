import Foundation
import Testing
import ConnorGraphAgent
@testable import ConnorGraphAppSupport
// Source assertions only; no Apple build or test execution on this host.
@Suite("Ordinary reminder submission receipts") struct AccountLedgerScheduleNoticeTests {
    typealias Record = [String: ConnorJSONValue]
    private func t(_ v: Record,_ k: String) -> String { AccountLedgerContract.text(v,k) }
    @Test func independentIdentityTransitionsAndExplicitRetry() throws {
        let rootURL = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent(); let f = try JSONDecoder().decode(Record.self,from: Data(contentsOf: rootURL.appendingPathComponent("docs/ledger-fixtures/schedule-notice-v1.json"))); guard case let .object(p)? = f["plan"], case let .object(r)? = f["reminder"], case let .array(steps)? = f["steps"] else { throw AccountLedgerError.invalid("fixture") }
        let root = try AccountLedgerScheduleNotice.reserve(reminder: r,plan: p,date: "2026-01-31",occurrenceRevision: "",request: t(f,"request"),recordedAt: t(f,"recordedAt")); #expect(f["expectedNotice"] == .object(root)); try AccountLedgerContract.validate(collection: "finance_plans",value: root); #expect(!AccountLedgerSchedule.isSchedule(collection: "finance_plans",value: root)); #expect(!AccountLedgerScheduleReminder.isReminder(collection: "finance_plans",value: root)); var current = root
        for s in steps { guard case let .object(step) = s else { throw AccountLedgerError.invalid("fixture") }; current = try AccountLedgerScheduleNotice.transition(old: current,state: t(step,"state"),request: t(step,"request"),recordedAt: t(step,"recordedAt"),error: t(step,"lastError")); #expect(step["expected"] == .object(current)) }
        let retry = try AccountLedgerScheduleNotice.transition(old: current,state: "reserved",request: "explicit-retry",recordedAt: "2026-01-28T12:03:00.000Z",retry: .init(reminder: r,plan: p,occurrenceRevision: "",reason: "明确重试，已知上次结果可能未知")); #expect(retry["id"] == root["id"]); #expect(retry["noticeRevisionId"] == root["noticeRevisionId"]); #expect(retry["attemptNo"] == .number(1))
        #expect(throws: (any Error).self) { try AccountLedgerScheduleNotice.transition(old: root,state: "submitted",request: "skip-attempt",recordedAt: "2026-01-28T12:01:00.000Z") }; #expect(throws: (any Error).self) { try AccountLedgerScheduleNotice.transition(old: current,state: "reserved",request: "auto-retry",recordedAt: "2026-01-28T12:03:00.000Z") }
        for (key,value) in [("attemptNo",ConnorJSONValue.string("0")),("attemptNo",.number(-1)),("attemptNo",.number(1001)),("noticeVersion",.string("1")),("dueDate",.string("2026-02-29")),("recordedAt",.string("2026-02-29T12:00:00.000Z")),("recordedAt",.string("2026-01-28T12:00:00Z")),("occurrenceRevisionId",.null),("state",.string("delivered")),("lastError",.string("error")),("unknown",.bool(true))] { var bad = root; bad[key] = value; #expect(throws: (any Error).self) { try AccountLedgerContract.validate(collection: "finance_plans",value: bad) } }
    }
}
