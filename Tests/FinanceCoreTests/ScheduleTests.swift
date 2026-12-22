import XCTest
#if FINANCE_ISOLATED_TESTS
import CryptoKit
#endif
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
    #if FINANCE_ISOLATED_TESTS
    func testPrivateReminderDatesOnlyIncludeUnpaidDeviceOccurrences() throws {
        let sample=try ScheduleSample.load()
        var journal=Journal(currency:sample.currency,timezone:"Asia/Shanghai",
                            accounts:[sample.funding:.asset,sample.expense:.expense],liquid:[sample.funding])
        var plan=try sample.schedule()
        let key=SymmetricKey(size:.bits256)
        func save(_ value:PaymentSchedule) throws {
            let revision=try journal.scheduleRevision(value)
            _=try journal.apply(Mutation(requestID:financeID(),bookID:journal.bookID,currency:sample.currency,
                                           changes:[],schedule:revision),sync:false)
        }
        try save(plan)
        let device=plan.plan.reminderDevice
        let first=try LocalReminderDates(journal:journal,device:device,key:key,now:.distantPast)
        XCTAssertEqual(first.requests.count,sample.dates.count)
        XCTAssertTrue(try LocalReminderDates(journal:journal,device:"other",key:key,now:.distantPast).requests.isEmpty)
        try plan.apply(.skip,original:sample.dates[0],in:journal)
        try save(plan)
        let next=try LocalReminderDates(journal:journal,device:device,key:key,now:.distantPast)
        XCTAssertEqual(first.requests.count-next.requests.count,1)
        XCTAssertTrue(Set(next.requests.keys).isSubset(of:Set(first.requests.keys)))
    }
    #endif

    func testSeparateMerchantsMatchOnlyConfirmedScheduleVersions() throws {
        var journal=Journal(currency:.CNY,timezone:"Asia/Shanghai",accounts:["bank":.asset,"food":.expense],liquid:["bank"])
        for merchant in ["甲","乙"] {
            for day in ["2024-01-31","2024-02-29","2024-03-31"] {
                let command=try ManualPosting(kind:.expense,funding:"bank",date:day,
                    lines:[.init(account:"food",minor:"3800")],privateMerchant:merchant).command(in:journal)
                _=try journal.apply(command,sync:false)
            }
        }
        let matches=try RecurringExpense.suggestions(in:journal)
        XCTAssertEqual(matches.count,2)
        let first=try XCTUnwrap(matches.first { $0.merchant=="甲" })
        XCTAssertEqual(first.next,"2024-04-30")
        let schedule=try first.prepare(in:journal,through:"2024-05-31",device:"d")
        XCTAssertEqual(schedule.occurrences.last?.due,"2024-05-31")
        XCTAssertEqual(schedule.occurrences.compactMap(\.matched),first.ids)
        let revision=try journal.scheduleRevision(schedule)
        XCTAssertEqual(revision.postingHeads.count,3)
        _=try journal.apply(Mutation(requestID:financeID(),bookID:journal.bookID,currency:.CNY,changes:[],schedule:revision),sync:false)
        let restored=try journal.verifiedReplay()
        XCTAssertEqual(try RecurringExpense.suggestions(in:restored).map(\.merchant),["乙"])
        XCTAssertThrowsError(try first.prepare(in:restored,through:"2024-05-31",device:"d"))
        XCTAssertEqual(restored.ledger.transactions.count,6)
    }

    func testScheduleAndPaymentShareOneConfirmedVersion() throws {
        let sample = try ScheduleSample.load()
        var journal = Journal(currency: sample.currency, timezone: "Asia/Shanghai",
                              accounts: [sample.funding: .asset, sample.expense: .expense], liquid: [sample.funding])
        let plan = try sample.schedule()
        let initial = try journal.scheduleRevision(plan)
        _ = try journal.apply(Mutation(requestID: financeID(), bookID: journal.bookID, currency: sample.currency,
                                      changes: [], schedule: initial), sync: false)
        let input = try journal.paymentMutation(plan: sample.plan_id, original: sample.dates[0], day: sample.dates[0], separate: false)
        let operation = try XCTUnwrap(input.schedule?.paid?.operation)
        XCTAssertThrowsError(try journal.apply(input, sync: true, operationID: operation))
        XCTAssertThrowsError(try journal.apply(input, sync: false))
        XCTAssertTrue(journal.ledger.transactions.isEmpty)
        _ = try journal.apply(input, sync: false, operationID: operation)
        XCTAssertEqual(journal.history.count, 2)
        XCTAssertThrowsError(try journal.paymentMutation(plan: sample.plan_id, original: sample.dates[1],
                                                         day: sample.dates[0], separate: false))
        let second = try journal.paymentMutation(plan: sample.plan_id, original: sample.dates[1], day: sample.dates[0], separate: true)
        _ = try journal.apply(second, sync: false, operationID: XCTUnwrap(second.schedule?.paid?.operation))
        let copy = try journal.verifiedReplay()
        XCTAssertEqual(copy.ledger.transactions.count, 2)
        let review = try XCTUnwrap(copy.scheduleReview(sample.plan_id))
        XCTAssertEqual(review.schedule.occurrences.filter { $0.matched != nil }.count, 2)
        XCTAssertTrue(review.stale.isEmpty)
    }

    func testSplitScheduledRepaymentSurvivesReplay() throws {
        var journal = Journal(currency: .CNY, timezone: "Asia/Shanghai",
                              accounts: ["bank": .asset,"card": .liability,"interest": .expense,"fee": .expense], liquid: ["bank"])
        let date = "2024-02-29"
        let plan = try PaymentSchedule(MonthlyPlan(id: "debt", version: "1", anchor: date, through: "2024-04-30",
            currency: .CNY, minor: 2000, funding: "bank", target: "card", reminderDevice: "local", leadDays: 0))
        let initial = try journal.scheduleRevision(plan)
        _ = try journal.apply(Mutation(requestID: financeID(), bookID: journal.bookID, currency: .CNY,
                                      changes: [], schedule: initial), sync: false)
        let fee = try Entry("fee",50)
        XCTAssertThrowsError(try journal.paymentMutation(plan: "debt", original: date, day: date, separate: false,
                                                        interest: Entry("interest",1950), fee: fee))
        XCTAssertThrowsError(try journal.paymentMutation(plan: "debt", original: date, day: date, separate: false,
                                                        interest: fee, fee: fee))
        let command = try journal.paymentMutation(plan: "debt", original: date, day: date, separate: false,
                                                  interest: Entry("interest",150), fee: fee)
        _ = try journal.apply(command, sync: false, operationID: XCTUnwrap(command.schedule?.paid?.operation))
        XCTAssertThrowsError(try journal.paymentMutation(plan: "debt", original: "2024-03-29", day: date, separate: false))
        let copy = try JSONDecoder().decode(Journal.self, from: JSONEncoder().encode(journal)).verifiedReplay()
        let totals = try copy.ledger.statement(from: "2024-02-01", until: "2024-03-01", liquid: ["bank"])
        XCTAssertEqual(totals.expense,200)
        XCTAssertEqual(totals.balances["card"],1800)
        XCTAssertEqual(totals.cashFlow,-2000)
        XCTAssertEqual(totals.categories["interest"],150)
        XCTAssertEqual(totals.categories["fee"],50)
        var branch = copy
        let undo = try branch.reversePayment(plan: "debt", original: date)
        let operation = try XCTUnwrap(undo.schedule?.paid?.operation)
        XCTAssertThrowsError(try branch.apply(undo, sync: true, operationID: operation))
        _ = try branch.apply(undo, sync: false, operationID: operation)
        XCTAssertThrowsError(try branch.reversePayment(plan: "debt", original: date))
        let restored = try branch.verifiedReplay()
        XCTAssertTrue(restored.ledger.transactions.isEmpty)
        XCTAssertEqual(restored.history[undo.requestID]?.reversals.first?.entries.count, 4)
        XCTAssertEqual(try restored.scheduleReview("debt")?.schedule.occurrences.first?.unpaid, true)
        XCTAssertEqual(copy.ledger.transactions.count,1)
    }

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
