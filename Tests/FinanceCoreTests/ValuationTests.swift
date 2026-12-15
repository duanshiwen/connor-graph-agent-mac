import XCTest
@testable import FinanceCore

struct HoldingSample: Decodable {
    let account, instrument, unit_scale: String
    let currency: Currency
    let events: [Trade]
    let snapshot, closed, fx: [String: String]

    static func load() throws -> Self {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "valuation-v1", withExtension: "json"))
        return try JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
    }

    func holding(price: Holding.Price?, events alternative: [Trade]? = nil) throws -> Holding {
        Holding(key: .init(account: account, instrument: instrument, currency: currency),
                unitScale: try XCTUnwrap(Int(unit_scale)), events: alternative ?? events, price: price)
    }
}

final class ValuationTests: XCTestCase {
    func testSharedValuation() throws {
        let v = try HoldingSample.load()
        let day = try XCTUnwrap(v.snapshot["through"])
        let price = try XCTUnwrap(Int64(v.snapshot["price_minor"] ?? ""))
        let book = try XCTUnwrap(Int64(v.snapshot["book_net"] ?? ""))
        let holding = try v.holding(price: .init(date: day, source: "fixture", minor: price), events: v.events + v.events)
        let portfolio = try Portfolio(holdings: [holding], through: day, currency: v.currency, bookNet: book)
        let current = try XCTUnwrap(portfolio.values.first)
        XCTAssertEqual(String(try XCTUnwrap(current.market)), v.snapshot["market"])
        XCTAssertEqual(String(try XCTUnwrap(current.unrealized)), v.snapshot["unrealized"])
        XCTAssertEqual(String(try XCTUnwrap(portfolio.valuedNet)), v.snapshot["valued_net"])
        let closed = try v.holding(price: nil).project(through: XCTUnwrap(v.closed["through"]))
        for (value, expected) in [(current,v.snapshot), (closed,v.closed)] {
            XCTAssertEqual(String(value.units), expected["units"])
            XCTAssertEqual(String(value.cost), expected["cost"])
            XCTAssertEqual(String(value.realized), expected["realized"])
            XCTAssertEqual(String(value.dividends), expected["dividends"])
        }
        let quote = try ExchangeQuote(from: XCTUnwrap(Currency(rawValue: v.fx["from"] ?? "")),
                                      to: XCTUnwrap(Currency(rawValue: v.fx["to"] ?? "")),
                                      date: day, rate: XCTUnwrap(v.fx["rate"]), source: "fixture")
        let converted = try quote.convert(XCTUnwrap(Int64(v.fx["input"] ?? "")), through: day)
        XCTAssertEqual(String(try XCTUnwrap(converted)), v.fx["converted"])
        XCTAssertNil(try quote.convert(10000, through: "2024-03-01"))
        XCTAssertThrowsError(try quote.convert(10000, through: "2024-02-28"))
    }

    func testQuoteBoundariesAndReplay() throws {
        let v = try HoldingSample.load()
        let day = "2024-02-29"
        var quote = Holding.Price(date: "2024-02-28", source: "fixture", minor: 1200)
        for price in [nil, quote] {
            let holding = try v.holding(price: price)
            let portfolio = try Portfolio(holdings: [holding], through: day, currency: v.currency, bookNet: 100000)
            XCTAssertNil(portfolio.valuedNet)
            XCTAssertEqual(portfolio.missingPrices, [holding.key])
        }
        quote.confirmedPrior = true
        XCTAssertEqual(try v.holding(price: quote).project(through: day).market, 7200)
        XCTAssertThrowsError(try v.holding(price: quote).project(through: "2024-02-27"))
        let bad = Trade(id: "t1", date: day, kind: .buy, units: "2", gross: "100", fee: "0")
        XCTAssertThrowsError(try v.holding(price: quote, events: v.events + [bad]).project(through: day))
        XCTAssertThrowsError(try v.holding(price: nil, events: [v.events[1]]).project(through: day))
        let fractional = Holding(key: .init(account: "a", instrument: "b", currency: .CNY), unitScale: 1,
                                 events: [bad], price: .init(date: day, source: "fixture", minor: 100))
        XCTAssertEqual(try fractional.project(through: day).market, 20)
    }
}
