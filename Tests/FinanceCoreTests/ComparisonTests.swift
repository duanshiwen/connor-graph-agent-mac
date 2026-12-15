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
    func testCheckedPeriodHistory() throws {
        var j = Journal(currency: .CNY, timezone: "Asia/Shanghai",
                        accounts: ["bank": .asset, "food": .expense], liquid: ["bank"])
        let through = "2024-02-29"
        XCTAssertThrowsError(try Reconciliation(j, account: "bank", through: through, balance: "1"))
        let check = try Reconciliation(j, account: "bank", through: through, balance: "0")
        let confirm = Mutation(requestID: financeID(), bookID: j.bookID, currency: .CNY,
                               changes: [], reconciliation: check)
        let first = try j.apply(confirm, sync: false)
        j = try JSONDecoder().decode(Journal.self, from: JSONEncoder().encode(j))
        XCTAssertEqual(j.history[confirm.requestID]?.command.reconciliation, check)
        let tx = try Posting(id: "a", business_date: "2024-03-01", entries: [Entry("bank", -1), Entry("food", 1)])
        let create = Mutation(requestID: financeID(), bookID: j.bookID, currency: .CNY,
                              changes: [Revision(txID: "a", parent: nil, replacement: tx)])
        let head = try j.apply(create, sync: false)
        XCTAssertTrue(check.matches(j))
        let earlier = Posting(id: "a", business_date: through, entries: tx.entries)
        let edit = Mutation(requestID: financeID(), bookID: j.bookID, currency: .CNY,
                            changes: [Revision(txID: "a", parent: head, replacement: earlier)])
        let updated = try j.apply(edit, sync: false)
        XCTAssertFalse(check.matches(j))
        _ = try j.apply(Mutation(requestID: financeID(), bookID: j.bookID, currency: .CNY,
                                 changes: [Revision(txID: "a", parent: updated, replacement: nil)]), sync: false)
        XCTAssertFalse(check.matches(j))
        XCTAssertEqual(try j.apply(confirm, sync: false), first)
        XCTAssertThrowsError(try j.apply(Mutation(requestID: financeID(), bookID: j.bookID, currency: .CNY,
                                                   changes: [], reconciliation: check), sync: false))
    }
    func testExplicitAdjustments() throws {
        let day = "2024-02-29"
        var j = Journal(currency: .CNY, timezone: "Asia/Shanghai",
                        accounts: ["bank": .asset, "card": .liability], liquid: ["bank"])
        let tx = try Posting(id: "a", business_date: day, entries: [Entry("bank", -200), Entry("card", 200)])
        _ = try j.apply(Mutation(requestID: financeID(), bookID: j.bookID, currency: .CNY,
                                 changes: [Revision(txID: tx.id, parent: nil, replacement: tx)]), sync: false)
        let before = try j.summary()
        for (id, target, amount) in [("card", "-1.50", Int64(-50)), ("bank", "0", Int64(200))] {
            let check = try Reconciliation(j, account: id, through: day, balance: target, adjusting: true)
            let command = try check.adjustment(in: j)
            XCTAssertEqual(command.changes.first?.replacement?.entries.first?.amount, amount)
            XCTAssertThrowsError(try j.apply(command, sync: true))
            let op = try j.apply(command, sync: false)
            XCTAssertEqual(try j.apply(command, sync: false), op)
            XCTAssertThrowsError(try check.adjustment(in: j))
            XCTAssertEqual(try BalanceComparison(j, account: id, through: day, balance: target).difference, 0)
            XCTAssertThrowsError(try Reconciliation(j, account: id, through: day, balance: target, adjusting: true))
        }
        let after = try j.summary()
        XCTAssertEqual(after.cashFlow, before.cashFlow)
        XCTAssertEqual(after.income, before.income)
        XCTAssertEqual(after.expense, before.expense)
        XCTAssertEqual(after.balances["adjustment"], -150)
        XCTAssertFalse(j.history.values.contains { $0.command.reconciliation != nil })
        let invalid = Journal(currency: .CNY, timezone: "Asia/Shanghai",
                              accounts: ["bank": .asset, "adjustment": .income], liquid: ["bank"])
        let check = try Reconciliation(invalid, account: "bank", through: day, balance: "1", adjusting: true)
        XCTAssertThrowsError(try check.adjustment(in: invalid))
    }
}
