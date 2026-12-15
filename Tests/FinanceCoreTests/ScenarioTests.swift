import Foundation
import XCTest
@testable import FinanceCore

final class ScenarioTests: XCTestCase {
    struct Scenarios: Decodable {
        struct Step: Decodable {
            let id: String
            let date, target, action, original_tx_id, error: String?
            let entries: [Entry]?
            let expected: [String: String]?
        }
        struct Budget: Decodable { let category_id, cap_minor: String }
        struct Input: Decodable {
            let currency: Currency
            let timezone, opening_date: String
            let accounts: [String: AccountKind]
            let initial_entries: [Entry]
            let periods: [[String]]
            let steps: [Step]
            let budget: Budget
        }
        struct Money: Decodable {
            let input: [[String]]
            let fx_same_scale: [[String?]]
        }
        let ledger: Input
        let money: Money
    }

    func fixture() throws -> Scenarios {
        let file = try XCTUnwrap(Bundle.module.url(forResource: "scenarios-v1", withExtension: "json"))
        return try JSONDecoder().decode(Scenarios.self, from: Data(contentsOf: file))
    }

    func testLedgerScenarios() throws {
        let data = try fixture().ledger
        var j = Journal(currency: data.currency, timezone: data.timezone, accounts: data.accounts, liquid: ["bank", "cash"])
        j.openingDates = data.accounts.mapValues { _ in data.opening_date }
        let opening = Posting(id: "opening", business_date: data.opening_date, entries: data.initial_entries)
        let start = Revision(txID: opening.id, parent: nil, replacement: opening)
        _ = try j.apply(Mutation(requestID: "start", bookID: j.bookID, currency: data.currency, changes: [start]), sync: false)
        var previous = [String: Posting]()
        for step in data.steps {
            let id = step.target ?? step.id
            let change: Posting?
            switch step.action {
            case "reverse": change = nil
            case "restore": change = try XCTUnwrap(previous[id])
            default:
                change = try Posting(id: id, business_date: XCTUnwrap(step.date), entries: XCTUnwrap(step.entries),
                                     original_tx_id: step.original_tx_id)
            }
            let revision = Revision(txID: id, parent: j.heads[id], replacement: change)
            let command = Mutation(requestID: step.id, bookID: j.bookID, currency: data.currency, changes: [revision])
            if let code = step.error {
                let before = try j.summary()
                XCTAssertThrowsError(try j.apply(command, sync: false), code) { error in
                    let expected: FinanceError = code == "OVERFLOW" ? .overflow : code == "UNBALANCED" ? .unbalanced : .invalid
                    XCTAssertEqual(error as? FinanceError, expected)
                }
                XCTAssertEqual(try j.summary(), before)
                continue
            }
            _ = try j.apply(command, sync: false)
            if let change { previous[id] = change }
            let all = try j.summary()
            let feb = try j.ledger.statement(from: data.periods[0][0], until: data.periods[0][1], liquid: j.liquid)
            let march = try j.ledger.statement(from: data.periods[1][0], until: data.periods[1][1], liquid: j.liquid)
            let category = data.budget.category_id
            let cap = try XCTUnwrap(Int64(data.budget.cap_minor))
            let first = try FinanceAnalysis.budget(cap: cap, prior: nil, spent: feb.categories[category] ?? 0)
            let second = try FinanceAnalysis.budget(cap: cap, prior: first, spent: march.categories[category] ?? 0)
            var metrics = all.balances
            metrics["budget_left"] = (step.date ?? "") < data.periods[1][0] ? first : second
            metrics["debt"] = all.debt
            metrics["income"] = all.income
            metrics["expense"] = all.expense
            metrics["net_assets"] = all.netAssets
            metrics["surplus"] = all.surplus
            metrics["cash_flow"] = all.cashFlow
            metrics["march_expense"] = march.expense
            metrics["feb_income"] = feb.income
            metrics["march_income"] = march.income
            for (field, value) in try XCTUnwrap(step.expected) {
                XCTAssertEqual(metrics[field], Int64(value), step.id + " / " + field)
            }
        }
    }

    func testMoneyScenarios() throws {
        let data = try fixture().money
        for row in data.input {
            let currency = try XCTUnwrap(Currency(rawValue: row[0]))
            if let value = Int64(row[2]) { XCTAssertEqual(try currency.parse(row[1]), value) }
            else { XCTAssertThrowsError(try currency.parse(row[1])) }
        }
        for row in data.fx_same_scale {
            let value = try XCTUnwrap(row[0].flatMap(Int64.init))
            let actual = try FinanceAnalysis.convert(value, from: .USD, to: .CNY, rate: row[1])
            XCTAssertEqual(actual, row[2].flatMap(Int64.init))
        }
    }
}
