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
    @Test func lifecycleKeepsOriginalReceiptsAfterEndAndDeletionWithoutPostingMoney() throws {
        typealias Record = [String: ConnorJSONValue]
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("schedule-service-" + UUID().uuidString); defer { try? FileManager.default.removeItem(at: directory) }; let store = try AccountLedgerStore(url: directory.appendingPathComponent("a.sqlite"),owner: { "alice" }); let s = AccountLedgerService(store: store)
        let rootURL = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent(); let f = try JSONDecoder().decode(Record.self,from: Data(contentsOf: rootURL.appendingPathComponent("docs/ledger-fixtures/budget-v1.json"))); guard case let .object(book)? = f["book"] else { throw AccountLedgerError.invalid("fixture") }
        for (collection,values) in [("finance_books",[book]),("finance_accounts",AccountLedgerReviewUI.rows(f,"accounts")),("finance_transactions",AccountLedgerReviewUI.rows(f,"transactions"))] { for v in values { _ = try store.applyRemote(collection: collection,id: AccountLedgerContract.text(v,"id"),value: v,deleted: false,version: 1) } }
        let money = try store.list(collection: "finance_transactions",bookID: "book")
        let plan = try s.createSchedule(bookID: "book",name: "月末订阅",currency: "CNY",type: "subscription",fromAccountID: "cash",toAccountID: "expense",start: "2026-01-31",until: "2026-05-01",anchor: 31,months: 1,lead: 3,expectedMinor: "5000",requestID: "schedule-calendar"); let id = AccountLedgerContract.text(plan,"id"); let initial = AccountLedgerContract.text(plan,"revisionId")
        let adjusted = try s.updateSchedule(bookID: "book",id: id,name: "调整后",fromAccountID: "cash",toAccountID: "expense",start: "2026-01-31",until: "2026-06-01",anchor: 31,months: 1,lead: 5,expectedMinor: "6000",expectedRevisionID: initial,requestID: "adjust-schedule")
        #expect(throws: (any Error).self) { try s.setScheduleStatus(bookID: "book",id: id,status: "paused",expectedRevisionID: initial,requestID: "stale-status") }
        let ended = try s.setScheduleStatus(bookID: "book",id: id,status: "ended",expectedRevisionID: AccountLedgerContract.text(adjusted,"revisionId"),requestID: "end-schedule"); #expect(try s.schedules(bookID: "book")["totalCount"] == .number(0)); #expect(try s.schedules(bookID: "book",includeEnded: true)["totalCount"] == .number(1))
        var deleted = ended; deleted["parentRevisionId"] = ended["revisionId"]; deleted["revisionId"] = .string("deleted_schedule_service"); try store.save(collection: "finance_plans",value: deleted,requestID: "delete-schedule",deleted: true)
        #expect(try s.createSchedule(bookID: "book",name: "月末订阅",currency: "CNY",type: "subscription",fromAccountID: "cash",toAccountID: "expense",start: "2026-01-31",until: "2026-05-01",anchor: 31,months: 1,lead: 3,expectedMinor: "5000",requestID: "schedule-calendar") == plan)
        #expect(try s.setScheduleStatus(bookID: "book",id: id,status: "ended",expectedRevisionID: AccountLedgerContract.text(adjusted,"revisionId"),requestID: "end-schedule") == ended); #expect(try store.get(collection: "finance_plans",id: id) == nil); #expect(try store.list(collection: "finance_transactions",bookID: "book") == money)
    }

}
