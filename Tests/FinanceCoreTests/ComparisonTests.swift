import XCTest
@testable import FinanceCore

final class ComparisonTests: XCTestCase {
    func testCutoffAndOverpayment() throws {
        var j = Journal(currency: .CNY, timezone: "Asia/Shanghai",
                        accounts: ["bank": .asset, "card": .liability], liquid: ["bank"])
        j.ledger.transactions = try ["2024-02-29", "2024-03-01"].map {
            Posting(id: $0, business_date: $0, entries: [try Entry("bank", -200), try Entry("card", 200)])
        }
        let c = try BalanceComparison(j, account: "card", through: "2024-02-29", balance: "-1.50")
        XCTAssertEqual(c.items.count, 1)
        XCTAssertEqual(c.book, -200)
        XCTAssertEqual(c.difference, 50)
        XCTAssertEqual(try BalanceComparison(j, account: "bank", through: "2024-03-01", balance: "0").difference, 400)
        j.unknown.insert("card")
        XCTAssertThrowsError(try BalanceComparison(j, account: "card", through: "2024-02-29", balance: "0"))
    }
}
