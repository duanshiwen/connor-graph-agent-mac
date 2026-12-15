#if FINANCE_ISOLATED_TESTS
import XCTest
import CryptoKit
@testable import FinanceCore

final class ScheduleApprovalTests: XCTestCase, @unchecked Sendable {
    func testPersistAndRecheck() async throws {
        let v = try ScheduleSample.load(), j = try v.journal()
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(financeID())
        defer { try? FileManager.default.removeItem(at: file) }
        let key = SymmetricKey(size: .bits256)
        let scope = FinanceSession.Scope(owner: "42", device: "d1", session: "s", epoch: "1", generation: 1)
        let session = try FinanceSession(scope: scope, foreground: true, unlocked: true, writable: true)
        let service = FinanceService(isolated: j, file: file, session: session, testKey: key)
        func reopen() throws -> Journal {
            let box = try AES.GCM.SealedBox(combined: Data(contentsOf: file))
            let bytes = try AES.GCM.open(box, using: key, authenticating: session.storageBinding)
            return try JSONDecoder().decode(Journal.self, from: bytes)
        }
        var schedule = try v.schedule()
        try schedule.apply(.match("paid"), original: v.dates[1], in: j)
        _ = try schedule.reminders(on: v.reminder.date, device: "d1", allowed: true)
        let cancelled = try await service.prepareSchedule(schedule)
        await service.cancel()
        do { _ = try await service.confirmFromNativeView(cancelled); XCTFail() } catch FinanceError.stale {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        let draft = try await service.prepareSchedule(schedule)
        let op = try await service.confirmFromNativeView(draft)
        let retry = try await service.confirmFromNativeView(draft)
        XCTAssertEqual(op, retry)
        let saved = try reopen()
        var restored = try XCTUnwrap(saved.scheduleReview(v.plan_id)).schedule
        XCTAssertTrue(try restored.reminders(on: v.reminder.date, device: "d1", allowed: true).isEmpty)
        XCTAssertEqual(try restored.unpaid(), 6000)
        var other = try v.schedule("other")
        try other.apply(.match("paid"), original: v.dates[2], in: saved)
        do { _ = try await service.prepareSchedule(other); XCTFail() } catch FinanceError.duplicate {}
        let budget = MonthlyBudget(id: "video", firstMonth: "2024-01", lastMonth: "2024-03",
                                   expense: "video", cap: 5000, carryPositive: true)
        let budgetPreview = try await service.prepareBudget(budget)
        XCTAssertEqual(budgetPreview.command.budget?.remaining, [5000,8000,13000])
        _ = try await service.confirmFromNativeView(budgetPreview)
        XCTAssertEqual(try reopen().currentBudget("video")?.remaining, [5000,8000,13000])
        let undo = Mutation(requestID: financeID(), bookID: j.bookID, currency: j.ledger.currency,
                            changes: [Revision(txID: "paid", parent: j.heads["paid"], replacement: nil)])
        let reverse = try await service.prepare(undo)
        _ = try await service.confirmFromNativeView(reverse)
        let updated = try reopen()
        let review = try XCTUnwrap(updated.scheduleReview(v.plan_id))
        XCTAssertEqual(review.stale.map(\.original), [v.dates[1]])
        XCTAssertEqual(try review.schedule.unpaid(), 8000)
        XCTAssertEqual(try updated.currentBudget("video")?.remaining, [5000,10000,15000])
        XCTAssertEqual(try updated.summary().expense, 0)
        XCTAssertTrue(updated.pendingSeal.isEmpty)
    }
}
#endif
