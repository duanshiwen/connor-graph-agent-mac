#if FINANCE_ISOLATED_TESTS
import XCTest
import CryptoKit
@testable import FinanceCore

final class ReportTests: XCTestCase, @unchecked Sendable {
    func testFrozenEvidenceAndRecalculation() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(financeID())
        defer { try? FileManager.default.removeItem(at: file) }
        let key = SymmetricKey(size: .bits256)
        let scope = FinanceSession.Scope(owner: "42", device: "d", session: "s", epoch: "1", generation: 1)
        let session = try FinanceSession(scope: scope, foreground: true, unlocked: true, writable: true)
        var j = Journal(currency: .CNY, timezone: "Asia/Shanghai",
                        accounts: ["broker": .asset, "bank": .asset, "food": .expense, "opening": .equity],
                        liquid: ["bank"])
        let opening = try Posting(id: "base", business_date: "2024-01-01",
                                  entries: [Entry("broker",6120),Entry("bank",95880),Entry("opening",-102000)])
        let meal = try Posting(id: "meal", business_date: "2024-02-29",
                               entries: [Entry("food",2000),Entry("bank",-2000)])
        let head = try j.apply(Mutation(requestID: financeID(), bookID: j.bookID, currency: .CNY,
                                        changes: [opening,meal].map { Revision(txID: $0.id, parent: nil, replacement: $0) }),
                               sync: false)
        let service = FinanceService(isolated: j, file: file, session: session, testKey: key)
        let sample = try HoldingSample.load()
        let holding = try sample.holding(price: .init(date: "2024-02-29", source: "fixture", minor: 1200),
                                         events: Array(sample.events.prefix(3)))
        let rate = ExchangeQuote(from: .CNY, to: .USD, date: "2024-02-29", rate: "0.14", source: "fixture")
        var inputs = MonthReport.Inputs(month: "2024-02", display: .USD, holdings: [holding], closingRate: rate)
        let preview = try await service.prepareMonthReport(inputs)
        let original = try XCTUnwrap(preview.command.report)
        XCTAssertEqual(original.statement.netAssets, 100000)
        XCTAssertEqual(original.portfolio.valuedNet, 101080)
        XCTAssertEqual(original.translatedClosing, 14151)
        XCTAssertEqual(original.evidence.count, 2)
        XCTAssertEqual(original.gaps.count, 2)
        _ = try await service.confirmFromNativeView(preview)
        let changed = try Posting(id: "meal", business_date: "2024-03-01", entries: meal.entries)
        let correction = Mutation(requestID: financeID(), bookID: j.bookID, currency: .CNY,
                                  changes: [Revision(txID: "meal", parent: head, replacement: changed)])
        let draft = try await service.prepare(correction)
        _ = try await service.confirmFromNativeView(draft)
        inputs.previous = original.id
        inputs.closingRate = nil
        let recalc = try await service.prepareMonthReport(inputs)
        let revised = try XCTUnwrap(recalc.command.report)
        XCTAssertEqual(try revised.changes(since: original), ["meal"])
        XCTAssertEqual(revised.statement.expense, 0)
        XCTAssertNil(revised.translatedClosing)
        XCTAssertTrue(revised.gaps.contains("缺少期末汇率"))
        _ = try await service.confirmFromNativeView(recalc)
        await service.lock()
        let box = try AES.GCM.SealedBox(combined: Data(contentsOf: file))
        let raw = try AES.GCM.open(box, using: key, authenticating: session.storageBinding)
        let reopened = try JSONDecoder().decode(Journal.self, from: raw)
        XCTAssertEqual(reopened.reports.count, 2)
        XCTAssertEqual(reopened.history[original.id]?.command.report, original)
        XCTAssertEqual(reopened.history[revised.id]?.command.report, revised)
        XCTAssertEqual(try reopened.summary().expense, 2000)
        XCTAssertTrue(reopened.pendingSeal.isEmpty)
    }
}
#endif
