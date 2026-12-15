import XCTest
@testable import FinanceCore

struct ScheduleSample: Decodable {
    struct Step: Decodable {
        let action, original: String
        let transaction, to, unpaid, error: String?
    }
    struct Budget: Decodable {
        let cap: String
        let spent, carry_positive, no_carry: [String]
    }
    struct Reminder: Decodable { let device, lead_days, date, original: String }
    let plan_id, version, anchor, minor, funding, expense, through: String
    let currency: Currency
    let dates, expected_unpaid_by_month: [String]
    let steps: [Step]
    let transactions: [Posting]
    let budget: Budget
    let reminder: Reminder

    static func load() throws -> Self {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "schedule-v1", withExtension: "json"))
        return try JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
    }

    func journal() throws -> Journal {
        var j = Journal(currency: currency, timezone: "Asia/Shanghai",
                        accounts: [funding: .asset, expense: .expense], liquid: [funding])
        let changes = transactions.map { Revision(txID: $0.id, parent: nil, replacement: $0) }
        _ = try j.apply(Mutation(requestID: financeID(), bookID: j.bookID, currency: currency,
                                 changes: changes), sync: false)
        return j
    }

    func schedule(_ id: String? = nil) throws -> PaymentSchedule {
        try PaymentSchedule(MonthlyPlan(id: id ?? plan_id, version: version, anchor: anchor, through: through,
                                         currency: currency, minor: XCTUnwrap(Int64(minor)), funding: funding,
                                         target: expense, reminderDevice: reminder.device,
                                         leadDays: XCTUnwrap(Int(reminder.lead_days))))
    }
}

final class ScheduleTests: XCTestCase {
    func testSharedTimeline() throws {
        let v = try ScheduleSample.load()
        let j = try v.journal()
        var schedule = try v.schedule()
        XCTAssertEqual(schedule.occurrences.map(\.due), v.dates)
        for step in v.steps {
            let action: PaymentSchedule.Action
            switch step.action {
            case "match": action = .match(try XCTUnwrap(step.transaction))
            case "unmatch": action = .unmatch
            case "defer": action = .postpone(try XCTUnwrap(step.to))
            case "skip": action = .skip
            default: throw FinanceError.invalid
            }
            if step.error == "DUPLICATE_MATCH" {
                let before = schedule
                XCTAssertThrowsError(try schedule.apply(action, original: step.original, in: j)) {
                    XCTAssertEqual($0 as? FinanceError, .duplicate)
                }
                XCTAssertEqual(schedule, before)
            } else {
                try schedule.apply(action, original: step.original, in: j)
                XCTAssertEqual(String(try schedule.unpaid()), step.unpaid)
            }
        }
        let unpaid = try v.dates.map { try schedule.unpaid(month: String($0.prefix(7))) }
        XCTAssertEqual(unpaid.map { String($0) }, v.expected_unpaid_by_month)
        let months = unpaid.map { FinanceAnalysis.Month(income: 0, unpaid: $0, extra: 0) }
        XCTAssertEqual(try FinanceAnalysis.forecast(opening: 8000, months: months), [6000,6000,6000,4000])
        XCTAssertEqual(try j.summary().expense, 2000)
        let r = v.reminder
        XCTAssertTrue(try schedule.reminders(on: r.date, device: "other", allowed: true).isEmpty)
        XCTAssertTrue(try schedule.reminders(on: r.date, device: r.device, allowed: false).isEmpty)
        XCTAssertTrue(try schedule.dueCards(on: r.date).contains { $0.id.original == r.original })
        XCTAssertEqual(try schedule.reminders(on: r.date, device: r.device, allowed: true).map(\.original), [r.original])
        XCTAssertTrue(try schedule.reminders(on: r.date, device: r.device, allowed: true).isEmpty)
    }

    func testBudgetTimeline() throws {
        let b = try ScheduleSample.load().budget
        let cap = try XCTUnwrap(Int64(b.cap))
        let spent = try b.spent.map { try XCTUnwrap(Int64($0)) }
        let plain = try FinanceAnalysis.monthlyBudget(cap: cap, spent: spent)
        let carry = try FinanceAnalysis.monthlyBudget(cap: cap, spent: spent, carryPositive: true)
        XCTAssertEqual(plain.map { String($0) }, b.no_carry)
        XCTAssertEqual(carry.map { String($0) }, b.carry_positive)
        XCTAssertEqual(try FinanceAnalysis.monthlyBudget(cap: 200, spent: [-20, 100], carryPositive: true), [220,320])
    }
}
