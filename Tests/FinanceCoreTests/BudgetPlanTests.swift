#if FINANCE_ISOLATED_TESTS
import XCTest
import CryptoKit
@testable import FinanceCore

final class BudgetPlanTests: XCTestCase, @unchecked Sendable {
    private struct Fixture: Decodable {
        struct Expected: Decodable {
            let available, spent, remaining: String
            let hit: Bool
            let ids: [String]
        }
        let accounts: [String: AccountKind]
        let transactions: [Posting]
        let total, food: BudgetPlan
        let expected: [String: [Expected]]
    }

    private final class Clock: @unchecked Sendable {
        private let mutex = NSLock()
        private var instant = ContinuousClock.now
        func now() -> ContinuousClock.Instant { mutex.withLock { instant } }
        func expire() { mutex.withLock { instant = instant.advanced(by: .seconds(300)) } }
    }

    private func sample() throws -> (Fixture, Journal) {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "budgets-v1", withExtension: "json"))
        let f = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: url))
        var book = Journal(currency: .CNY, timezone: "Asia/Shanghai", accounts: f.accounts, liquid: ["bank"])
        let changes = f.transactions.map { Revision(txID: $0.id, parent: nil, replacement: $0) }
        _ = try book.apply(Mutation(requestID: financeID(), bookID: book.bookID, currency: .CNY, changes: changes), sync: false)
        return (f, book)
    }

    func testMonthlyRefundCarryThresholdAndRanges() throws {
        let (f, book) = try sample()
        for (key, plan) in [("total", f.total), ("food", f.food)] {
            let rows = try plan.rows(in: book.ledger)
            let expected = try XCTUnwrap(f.expected[key])
            XCTAssertEqual(rows.map(\.month), ["2024-01", "2024-02", "2024-03"])
            XCTAssertEqual(rows.count, expected.count)
            for (row, e) in zip(rows, expected) {
                XCTAssertEqual(String(row.available), e.available)
                XCTAssertEqual(String(row.spent), e.spent)
                XCTAssertEqual(String(row.remaining), e.remaining)
                XCTAssertEqual(row.hit, e.hit)
                XCTAssertEqual(row.ids, e.ids)
            }
        }
        func check(_ limits: [String], start: String = "2025-01-01", category: String = "*", threshold: Int = 80) throws {
            _ = try BudgetPlan(id: financeID(), category: category, from: start, limits: limits, carry: true,
                               threshold: threshold).rows(in: book.ledger)
        }
        try check([String(Int64.max)])
        for invalid in [[], ["0"], ["01"], ["-1"], [String(Int64.max), "1"], Array(repeating: "1", count: 121)] {
            XCTAssertThrowsError(try check(invalid))
        }
        XCTAssertThrowsError(try check(["1"], category: "bank"))
        XCTAssertThrowsError(try check(["1"], start: "2024-02-02"))
        XCTAssertThrowsError(try check(["1", "1"], start: "9999-12-01"))
        XCTAssertThrowsError(try check(["1"], threshold: 101))
    }

    func testBudgetVersionConfirmationReplayAndRecalculation() async throws {
        let (f, book) = try sample()
        let clock = Clock(), key = SymmetricKey(size: .bits256)
        let scope = FinanceSession.Scope(owner: "42", device: "d", session: "s", epoch: "1", generation: 1)
        let session = try FinanceSession(scope: scope, foreground: true, unlocked: true, writable: true)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(financeID())
        defer { try? FileManager.default.removeItem(at: file) }
        let service = FinanceService(isolated: book, file: file, session: session, testKey: key, now: { clock.now() })
        let cancelled = try await service.prepareBudgetPlan(f.total, expectedParent: nil, ledgerRevision: 1)
        await service.cancel()
        do { _ = try await service.confirmFromNativeView(cancelled); XCTFail() } catch FinanceError.stale {}
        let expired = try await service.prepareBudgetPlan(f.total, expectedParent: nil, ledgerRevision: 1)
        clock.expire()
        do { _ = try await service.confirmFromNativeView(expired); XCTFail() } catch FinanceError.stale {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        let first = try await service.prepareBudgetPlan(f.total, expectedParent: nil, ledgerRevision: 1)
        XCTAssertEqual(first.before, first.after)
        _ = try await service.confirmFromNativeView(first)
        let parent = first.command.requestID
        let revised = BudgetPlan(id: f.total.id, category: "*", from: f.total.from, limits: ["1","2","3"], carry: false, threshold: 90)
        for (head, revision) in [(nil as String?, 2), (parent, 1)] {
            do { _ = try await service.prepareBudgetPlan(revised, expectedParent: head, ledgerRevision: revision); XCTFail() }
            catch FinanceError.stale {}
        }
        let second = try await service.prepareBudgetPlan(revised, expectedParent: parent, ledgerRevision: 2)
        _ = try await service.confirmFromNativeView(second)
        let box = try AES.GCM.SealedBox(combined: Data(contentsOf: file))
        let raw = try AES.GCM.open(box, using: key, authenticating: session.storageBinding)
        var saved = try JSONDecoder().decode(Journal.self, from: raw).verifiedReplay()
        XCTAssertEqual(saved.ledger, book.ledger)
        let versions = saved.budgetHistory(revised.id).compactMap { $0.command.budget?.budget.plan }
        XCTAssertEqual(versions, [f.total, revised])
        _ = try saved.budgetRevision(f.food.budget())
        for id in [financeID(), revised.id] {
            let invalid = BudgetPlan(id: id, category: "*", from: "2024-03-01", limits: ["1"], carry: false, threshold: 1)
            XCTAssertThrowsError(try saved.budgetRevision(invalid.budget()))
        }
        let last = try XCTUnwrap(f.transactions.last)
        let undo = Revision(txID: last.id, parent: saved.heads[last.id], replacement: nil)
        _ = try saved.apply(Mutation(requestID: financeID(), bookID: saved.bookID, currency: .CNY, changes: [undo]), sync: false)
        saved = try saved.verifiedReplay()
        XCTAssertEqual(try saved.currentBudget(revised.id)?.remaining.last, 3)
        XCTAssertEqual(try versions.first?.rows(in: saved.ledger).last?.remaining, 25000)
    }
}
#endif
