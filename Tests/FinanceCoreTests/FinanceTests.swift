import Foundation
import XCTest
@testable import FinanceCore

final class FinanceTests: XCTestCase {
    struct Fixture: Decodable {
        let schema_version: String
        let expected, investment, fx: [String: String]
        struct Forecast: Decodable {
            let opening, income, expense: String
            let months: [String]
        }
        struct Claim: Decodable {
            let advance: String
            let settlements, remaining: [String]
        }
        let forecast: Forecast
        let claim: Claim
    }

    private func data() throws -> Data {
        try Data(contentsOf: XCTUnwrap(Bundle.module.url(forResource: "ledger-v1", withExtension: "json")))
    }

    private func number(_ raw: String?) throws -> Int64 {
        try XCTUnwrap(raw.flatMap(Int64.init))
    }

    func testGoldenProjection() throws {
        let raw = try data()
        let fixture = try JSONDecoder().decode(Fixture.self, from: raw)
        XCTAssertEqual(fixture.schema_version, "1")
        var ledger = try JSONDecoder().decode(Ledger.self, from: raw)
        for t in ledger.transactions { try t.validate(ledger.accounts) }
        for _ in 0..<2 {
            let report = try ledger.statement(from: "2026-12-01", until: "2027-01-01", liquid: ["bank", "cash"])
            XCTAssertEqual(try XCTUnwrap(report.balances["bank"]), try number(fixture.expected["bank"]))
            XCTAssertEqual(try XCTUnwrap(report.balances["cash"]), try number(fixture.expected["cash"]))
            XCTAssertEqual(report.debt, try number(fixture.expected["debt"]))
            XCTAssertEqual(report.expense, try number(fixture.expected["expense"]))
            XCTAssertEqual(report.income, try number(fixture.expected["income"]))
            XCTAssertEqual(report.cashFlow, 786800)
            XCTAssertEqual(report.surplus, try number(fixture.expected["surplus"]))
            XCTAssertEqual(report.netAssets, try number(fixture.expected["net_assets"]))
            ledger.transactions += ledger.transactions.reversed()
            ledger = try JSONDecoder().decode(Ledger.self, from: JSONEncoder().encode(ledger))
        }
        let incomplete = try ledger.statement(from: "2027-01-01", until: "2027-02-01", liquid: ["bank"], unknown: ["bank"])
        XCTAssertEqual(incomplete.expense, 0)
        XCTAssertNil(incomplete.netAssets)
        XCTAssertNil(incomplete.balances["bank"])
        ledger.transactions.append(Posting(id: "extra", business_date: "2027-01-01",
                                           entries: try [Entry("food", -3100), Entry("bank", 3100)], original_tx_id: "3"))
        XCTAssertThrowsError(try ledger.statement(from: "2026-12-01", until: "2028-01-01", liquid: []))
    }

    func testAnalysis() throws {
        let f = try JSONDecoder().decode(Fixture.self, from: data())
        let i = f.investment
        var position = Position()
        let units = try number(i["units"]), sold = try number(i["sold"])
        try position.buy(quantity: units, gross: units * number(i["buy_price"]), fee: number(i["buy_fee"]))
        try position.sell(quantity: sold, gross: sold * number(i["sell_price"]), fee: number(i["sell_fee"]))
        XCTAssertEqual(position.cost, try number(i["cost"]))
        XCTAssertEqual(position.realized, try number(i["gain"]))
        XCTAssertThrowsError(try position.sell(quantity: units, gross: 1, fee: 0))
        XCTAssertEqual(try FinanceAnalysis.convert(number(f.fx["usd"]), from: .USD, to: .CNY, rate: f.fx["rate"]), try number(f.fx["cny"]))
        XCTAssertNil(try FinanceAnalysis.convert(1, from: .EUR, to: .JPY, rate: nil))
        let month = try FinanceAnalysis.Month(income: number(f.forecast.income), unpaid: number(f.forecast.expense), extra: 0)
        XCTAssertEqual(try FinanceAnalysis.forecast(opening: number(f.forecast.opening), months: Array(repeating: month, count: f.forecast.months.count)), try f.forecast.months.map { try number($0) })
        XCTAssertEqual(try FinanceAnalysis.remaining(advance: number(f.claim.advance), receipts: f.claim.settlements.map { try number($0) }), try f.claim.remaining.map { try number($0) })
    }

    func testCrossScaleAndLongRates() throws {
        XCTAssertEqual(try FinanceAnalysis.convert(100, from: .JPY, to: .CNY, rate: "0.072"), 720)
        XCTAssertEqual(try FinanceAnalysis.convert(720, from: .CNY, to: .JPY, rate: "13.88888888888888888888888888888"), 100)
        XCTAssertEqual(try FinanceAnalysis.convert(1, from: .CNY, to: .USD, rate: "2.5" + String(repeating: "0", count: 47)), 2)
        XCTAssertEqual(try FinanceAnalysis.convert(-1, from: .CNY, to: .USD, rate: "2.5" + String(repeating: "0", count: 46) + "1"), -3)
        XCTAssertEqual(try FinanceAnalysis.convert(.max, from: .CNY, to: .USD, rate: "1.00000000000000000000000000000001"), .max)
        XCTAssertNil(try FinanceAnalysis.convert(100, from: .JPY, to: .USD, rate: nil))
        for invalid in ["0", "00.1", ".5", "1.", "0.0", "-1", "1e2", "1.2.3", String(repeating: "1", count: 51)] {
            XCTAssertThrowsError(try FinanceAnalysis.convert(1, from: .USD, to: .CNY, rate: invalid))
        }
        for rate in ["9223372036854775807.5", String(repeating: "9", count: 50)] {
            XCTAssertThrowsError(try FinanceAnalysis.convert(1, from: .USD, to: .CNY, rate: rate)) {
                XCTAssertEqual($0 as? FinanceError, .overflow)
            }
        }
    }

    func testBoundaries() throws {
        XCTAssertEqual(try Currency.CNY.parse("0.01"), 1)
        XCTAssertThrowsError(try Currency.CNY.parse("1.001"))
        XCTAssertThrowsError(try Currency.JPY.parse("1.0"))
        XCTAssertThrowsError(try Entry("bank", .min))
        XCTAssertEqual(try FinanceAnalysis.scale(5, by: 1, over: 2), 2)
        XCTAssertEqual(try FinanceAnalysis.scale(-7, by: 1, over: 2), -4)
        XCTAssertThrowsError(try FinanceAnalysis.scale(.max, by: 2, over: 1))
        XCTAssertEqual(try FinanceAnalysis.dueDate(year: 2028, month: 2, anchor: 31), "2028-02-29")
        XCTAssertEqual(try FinanceAnalysis.dueDate(year: 2028, month: 3, anchor: 31), "2028-03-31")
    }
}
