import Foundation
import Testing
import ConnorGraphAgent
@testable import ConnorGraphAppSupport
// Source assertions only; no compiler, test execution, simulator or device on this host.
@Suite("Explicit finance notification commands") struct AccountLedgerNoticeCommandsTests {
    typealias Record = [String: ConnorJSONValue]
    private func t(_ value: Record,_ key: String) -> String { AccountLedgerContract.text(value,key) }
    private func setup() throws -> (URL,AccountLedgerStore,AccountLedgerService,Record,Record,Record) {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let fixture = try JSONDecoder().decode(Record.self,from: Data(contentsOf: root.appendingPathComponent("docs/ledger-fixtures/budget-v1.json")))
        guard case let .object(book)? = fixture["book"], case let .array(accounts)? = fixture["accounts"], case let .array(transactions)? = fixture["transactions"] else { throw AccountLedgerError.invalid("fixture") }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("notice-commands-" + UUID().uuidString)
        let store = try AccountLedgerStore(url: directory.appendingPathComponent("ledger.sqlite"),owner: { "alice" }); let service = AccountLedgerService(store: store,reminderDeviceID: { "device_windows" })
        for (collection,values) in [("finance_books",[ConnorJSONValue.object(book)]),("finance_accounts",accounts),("finance_transactions",transactions)] { for item in values { guard case let .object(value) = item else { throw AccountLedgerError.invalid("fixture") }; try store.applyRemote(collection: collection,id: t(value,"id"),value: value,deleted: false,version: 1) } }
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = TimeZone(identifier: t(book,"timeZone"))!; let components = calendar.dateComponents([.year,.month,.day],from: Date()); let date = String(format: "%04d-%02d-%02d",components.year!,components.month!,components.day!)
        let plan = try service.createSchedule(bookID: "book",name: "通知计划",currency: "CNY",type: "subscription",fromAccountID: "cash",toAccountID: "expense",start: date,until: "10000-01-01",anchor: components.day!,months: 1,lead: 0,expectedMinor: "5000",requestID: "notice-command-plan")
        let route = try service.setScheduleReminder(bookID: "book",scheduleID: t(plan,"id"),deviceID: "device_windows",enabled: true,catchUpDays: 0,expectedRevisionID: "",requestID: "notice-command-route")
        let reserved = try AccountLedgerScheduleNotice.reserve(reminder: route,plan: plan,date: date,occurrenceRevision: "",request: "reserve-notice-command",recordedAt: "2026-01-28T12:00:00.000Z"); try store.save(collection: "finance_plans",value: reserved,requestID: "reserve-notice-command")
        let attempted = try AccountLedgerScheduleNotice.transition(old: reserved,state: "attempted",request: "attempt-notice-command",recordedAt: "2026-01-28T12:01:00.000Z"); try store.save(collection: "finance_plans",value: attempted,requestID: "attempt-notice-command")
        return (directory,store,service,plan,route,attempted)
    }
    @Test func retryPreservesSlotAndReceiptWhileRejectingChangedVersionsAndOwner() throws {
        let (directory,store,service,plan,route,notice) = try setup(); defer { try? FileManager.default.removeItem(at: directory) }
        let money = try store.list(collection: "finance_transactions",bookID: "book")
        #expect(throws: (any Error).self) { try service.retryScheduleNotice(bookID: "book",id: t(notice,"id"),expectedRevisionID: "",expectedPlanRevisionID: t(plan,"revisionId"),expectedReminderRevisionID: t(route,"revisionId"),expectedOccurrenceRevisionID: "",reason: "",requestID: "reserve-notice-command") }
        #expect(throws: (any Error).self) { try service.retryScheduleNotice(bookID: "book",id: t(notice,"id"),expectedRevisionID: t(notice,"revisionId"),expectedPlanRevisionID: "stale",expectedReminderRevisionID: t(route,"revisionId"),expectedOccurrenceRevisionID: "",reason: "明确重试",requestID: "stale-retry") }
        let other = AccountLedgerService(store: store,reminderDeviceID: { "another_device" })
        #expect(throws: (any Error).self) { try other.retryScheduleNotice(bookID: "book",id: t(notice,"id"),expectedRevisionID: t(notice,"revisionId"),expectedPlanRevisionID: t(plan,"revisionId"),expectedReminderRevisionID: t(route,"revisionId"),expectedOccurrenceRevisionID: "",reason: "明确重试",requestID: "wrong-owner-retry") }
        let retry = try service.retryScheduleNotice(bookID: "book",id: t(notice,"id"),expectedRevisionID: t(notice,"revisionId"),expectedPlanRevisionID: t(plan,"revisionId"),expectedReminderRevisionID: t(route,"revisionId"),expectedOccurrenceRevisionID: "",reason: "上次可能已经显示，明确重试",requestID: "explicit-retry")
        #expect(retry["id"] == notice["id"]); #expect(retry["noticeRevisionId"] == notice["noticeRevisionId"]); #expect(retry["attemptNo"] == .number(1)); #expect(retry["state"] == .string("reserved"))
        #expect(try service.retryScheduleNotice(bookID: "book",id: t(notice,"id"),expectedRevisionID: t(notice,"revisionId"),expectedPlanRevisionID: t(plan,"revisionId"),expectedReminderRevisionID: t(route,"revisionId"),expectedOccurrenceRevisionID: "",reason: "上次可能已经显示，明确重试",requestID: "explicit-retry") == retry)
        #expect(try store.list(collection: "finance_transactions",bookID: "book") == money)
    }
    @Test func cancelWorksForOrphanAndCachedReceiptCannotResurrectDeletion() throws {
        let (directory,store,service,plan,_,notice) = try setup(); defer { try? FileManager.default.removeItem(at: directory) }
        var deletedPlan = plan; deletedPlan["parentRevisionId"] = plan["revisionId"]; deletedPlan["revisionId"] = .string("deleted_plan"); try store.save(collection: "finance_plans",value: deletedPlan,requestID: "delete-plan",deleted: true)
        let cancelled = try service.cancelScheduleNotice(bookID: "book",id: t(notice,"id"),expectedRevisionID: t(notice,"revisionId"),requestID: "cancel-notice")
        let page = try service.scheduleNotices(bookID: "book",scheduleID: t(plan,"id"),offset: 0,limit: 1); #expect(page["totalCount"] == .number(1)); #expect(cancelled["state"] == .string("cancelled"))
        var deletedNotice = cancelled; deletedNotice["parentRevisionId"] = cancelled["revisionId"]; deletedNotice["revisionId"] = .string("deleted_notice"); try store.save(collection: "finance_plans",value: deletedNotice,requestID: "delete-notice",deleted: true)
        #expect(try service.cancelScheduleNotice(bookID: "book",id: t(notice,"id"),expectedRevisionID: t(notice,"revisionId"),requestID: "cancel-notice") == cancelled)
        #expect(try store.get(collection: "finance_plans",id: t(notice,"id")) == nil)
    }
}
