import Foundation
import Testing
import ConnorGraphAgent
@testable import ConnorGraphAppSupport
// SOURCE ASSERTIONS ONLY: not compiled or executed on this host.
@Suite("Explicit occurrence association") struct AccountLedgerOccurrenceServiceTests {
    typealias Record = [String: ConnorJSONValue]
    private func fixture(_ name: String) throws -> Record { let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent(); return try JSONDecoder().decode(Record.self,from: Data(contentsOf: root.appendingPathComponent("docs/ledger-fixtures/" + name + ".json"))) }
    private func rows(_ v: Record,_ k: String) -> [Record] { guard case let .array(values)? = v[k] else { return [] }; return values.compactMap { if case let .object(v) = $0 { return v }; return nil } }
    @Test func independentRefundAndOfflineEvidenceVectors() throws {
        for c in rows(try fixture("schedule-association-v1"),"cases") {
            guard case let .object(s)? = c["snapshot"], case let .object(book)? = s["book"] else { throw AccountLedgerError.invalid("fixture") }
            let plans = rows(s,"plans"); let snapshot = AccountLedgerOccurrenceProjection.Snapshot(book: book,plans: plans,accounts: rows(s,"accounts"),transactions: rows(s,"transactions"),batches: rows(s,"batches"),sources: rows(s,"sources"),conflicts: rows(s,"conflicts"))
            for expected in rows(c,"expected") { let result = try AccountLedgerOccurrenceProjection.preview(snapshot,plan: plans[0],date: AccountLedgerContract.text(expected,"dueDate")); for key in ["associatedMinor","needsReview","expectedAmountCovered"] { #expect(result[key] == expected[key]) }; #expect(result["sourceCoverage"] == .string("matched_recorded_transactions")); #expect(result["postedTransactionCount"] == .number(0)) }
        }
    }
    @Test func originalReceiptSurvivesDeletionWithoutChangingMoney() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("occurrence-service-" + UUID().uuidString); defer { try? FileManager.default.removeItem(at: directory) }; let store = try AccountLedgerStore(url: directory.appendingPathComponent("a.sqlite"),owner: { "alice" }); let service = AccountLedgerService(store: store); let f = try fixture("budget-v1"); guard case let .object(book)? = f["book"] else { throw AccountLedgerError.invalid("fixture") }
        for (collection,values) in [("finance_books",[book]),("finance_accounts",rows(f,"accounts")),("finance_transactions",rows(f,"transactions"))] { for v in values { _ = try store.applyRemote(collection: collection,id: AccountLedgerContract.text(v,"id"),value: v,deleted: false,version: 1) } }
        let money = try store.list(collection: "finance_transactions",bookID: "book"); let p = try service.createSchedule(bookID: "book",name: "周期",currency: "CNY",type: "subscription",fromAccountID: "cash",toAccountID: "expense",start: "2026-01-31",until: "2026-05-01",anchor: 31,months: 1,lead: 3,expectedMinor: "3800",requestID: "occurrence-plan"); let id = AccountLedgerContract.text(p,"id"); let revision = AccountLedgerContract.text(p,"revisionId")
        let value = try service.setScheduleOccurrence(bookID: "book",scheduleID: id,date: "2026-01-31",state: "skipped",reason: "跳过",links: [],expectedPlanRevisionID: revision,expectedOccurrenceRevisionID: "",requestID: "skip-january"); var deleted = value; deleted["parentRevisionId"] = value["revisionId"]; deleted["revisionId"] = .string("deleted_occurrence"); try store.save(collection: "finance_plans",value: deleted,requestID: "delete-occurrence",deleted: true)
        #expect(try service.setScheduleOccurrence(bookID: "book",scheduleID: id,date: "2026-01-31",state: "skipped",reason: "跳过",links: [],expectedPlanRevisionID: revision,expectedOccurrenceRevisionID: "",requestID: "skip-january") == value); #expect(try store.get(collection: "finance_plans",id: AccountLedgerContract.text(value,"id")) == nil); #expect(try store.list(collection: "finance_transactions",bookID: "book") == money)
    }
}
