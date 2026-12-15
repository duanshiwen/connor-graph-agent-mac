#if FINANCE_ISOLATED_TESTS
import XCTest
@testable import FinanceCore

final class TrendSnapshotTests: XCTestCase {
    private struct Base: Decodable {
        let accounts: [String: AccountKind]
        let transactions: [Posting]
    }

    private struct Fixture: Decodable {
        struct Category: Decodable {
            let amount: String
            let share: Int
            init(from decoder: Decoder) throws {
                var pair = try decoder.unkeyedContainer()
                amount = try pair.decode(String.self)
                share = try pair.decode(Int.self)
            }
        }
        let accounts: [String: AccountKind]
        let extra: [Posting]
        let from, until: String
        let daily_count: Int
        let weekly: [[String]]
        let categories: [String: Category]
    }

    private func sample() throws -> (Ledger, Fixture) {
        func data(_ name: String) throws -> Data {
            try Data(contentsOf: XCTUnwrap(Bundle.module.url(forResource: name, withExtension: "json")))
        }
        let base = try JSONDecoder().decode(Base.self, from: data("budgets-v1"))
        let f = try JSONDecoder().decode(Fixture.self, from: data("trends-v1"))
        return (Ledger(currency: .CNY, timezone: "Asia/Shanghai", accounts: base.accounts.merging(f.accounts) { a, _ in a },
                       transactions: base.transactions + f.extra), f)
    }

    func testDailyWeeklyCategoriesAndOriginalSnapshot() throws {
        var (ledger, f) = try sample()
        let first = ledger.transactions[0]
        ledger.transactions.append(first)
        let report = try TrendSnapshot(ledger: ledger, from: f.from, until: f.until)
        XCTAssertEqual(report.daily.count, f.daily_count)
        XCTAssertEqual(report.weekly.map { [$0.start, String($0.income), String($0.expense)] }, f.weekly)
        XCTAssertEqual(report.daily.first { $0.start == "2024-02-29" }?.expense, -1000)
        XCTAssertEqual(report.weekly[1].sources, [])
        XCTAssertEqual(report.weekly[0].sources, [first, f.extra[0]])
        XCTAssertEqual(report.categories.count, f.categories.count)
        for item in report.categories {
            let expected = try XCTUnwrap(f.categories[item.name])
            XCTAssertEqual(String(item.amount), expected.amount)
            XCTAssertEqual(item.basisPoints, expected.share)
            XCTAssertEqual(item.sources.map(\.id), ledger.transactions.dropLast().filter { tx in
                tx.entries.contains { $0.account == item.name }
            }.map(\.id).sorted())
        }
        ledger.transactions[0].note = "new revision"
        XCTAssertThrowsError(try TrendSnapshot(ledger: ledger, from: f.from, until: f.until))
        XCTAssertEqual(report.daily.first?.sources, [first])
    }

    func testExclusiveRangeRefundOnlyAndExactRounding() throws {
        let (ledger, f) = try sample()
        let refund = try TrendSnapshot(ledger: ledger, from: "2024-02-29", until: "2024-03-01")
        XCTAssertEqual(refund.categories.count, 1)
        XCTAssertEqual(refund.categories.first?.amount, -1000)
        XCTAssertNil(refund.categories.first?.basisPoints)
        let first = try TrendSnapshot(ledger: ledger, from: f.from, until: "2024-02-01")
        XCTAssertEqual(first.categories.map(\.basisPoints), [6666, 3333])
        XCTAssertEqual(try TrendSnapshot(ledger: ledger, from: "2024-01-01", until: "2025-01-01").daily.count, 366)
        XCTAssertThrowsError(try TrendSnapshot(ledger: ledger, from: "2024-01-01", until: "2025-01-02"))
        XCTAssertThrowsError(try TrendSnapshot(ledger: ledger, from: f.from, until: f.from))
        XCTAssertThrowsError(try TrendSnapshot(ledger: ledger, from: "2024-02-30", until: f.until))
    }
}
#endif
