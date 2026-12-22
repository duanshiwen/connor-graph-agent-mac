#if FINANCE_ISOLATED_TESTS
import XCTest
import CryptoKit
@testable import FinanceCore

final class VerifiedPlanningTests: XCTestCase, @unchecked Sendable {
    private func reconciled(_ opening: Int64) throws -> Journal {
        var j = Journal(currency: .CNY, timezone: "Asia/Shanghai",
                        accounts: ["bank": .asset, "opening": .equity, "video": .expense], liquid: ["bank"])
        let tx = try Posting(id: "initial", business_date: "2026-01-01",
                             entries: [Entry("bank", opening), Entry("opening", -opening)])
        _ = try j.apply(Mutation(requestID: financeID(), bookID: j.bookID, currency: .CNY,
                                 changes: [Revision(txID: tx.id, parent: nil, replacement: tx)]), sync: false)
        let check = try Reconciliation(j, account: "bank", through: "2026-12-31", balance: String(opening / 100))
        _ = try j.apply(Mutation(requestID: "statement", bookID: j.bookID, currency: .CNY,
                                 changes: [], reconciliation: check), sync: false)
        return j
    }

    func testCombinedCashChecksCountMonthlyAssumptionsOnce() throws {
        var j=Journal(currency:.CNY,timezone:"Asia/Shanghai",accounts:["bank":.asset,"wallet":.asset,"opening":.equity],liquid:["bank","wallet"])
        for code in ["bank","wallet"] {
            let row=try Posting(id:financeID(),business_date:"2026-01-01",entries:[Entry(code,500000),Entry("opening",-500000)])
            _=try j.apply(Mutation(requestID:financeID(),bookID:j.bookID,currency:.CNY,
                                    changes:[Revision(txID:row.id,parent:nil,replacement:row)]),sync:false)
        }
        for code in ["bank","wallet"] {
            let check=try Reconciliation(j,account:code,through:"2026-12-31",balance:"5000")
            _=try j.apply(Mutation(requestID:code,bookID:j.bookID,currency:.CNY,changes:[],reconciliation:check),sync:false)
        }
        let result=try j.verifiedForecast(statements:["bank","wallet"],through:"2027-06-30",income:300000,extra:500000)
        XCTAssertEqual(result.map(\.closing),[800000,600000,400000,200000,0,-200000])
        XCTAssertThrowsError(try j.verifiedForecast(statements:["bank","bank"],through:"2027-06-30",income:0,extra:0))
    }

    private func goals(_ reserve: Int64) -> [SavingsGoal] {
        [SavingsGoal(id: "10000000-0000-4000-8000-000000000001", name: "旅行",
                     target: 80000, allocated: 60000, due: "2027-03-31"),
         SavingsGoal(id: "10000000-0000-4000-8000-000000000002", name: "应急金",
                     target: 50000, allocated: reserve, due: "2027-02-28")]
    }

    func testPrincipalCeilingTracksRepaymentAndReservations() throws {
        var journal=Journal(currency:.CNY,timezone:"Asia/Shanghai",accounts:["bank":.asset,"card":.liability,"food":.expense],liquid:["bank"])
        let aliases=BookingIntent.Aliases(book:"b1",revision:"r17",funding:["loan":"card"],categories:[:])
        let device=financeID()
        let grant=PlanAuthority(budgets:false,device:device,liability:.init(statement:"checked",account:"card",funding:"bank"))
        let raw=#"{"tool":"finance.plan.prepare","arguments":{"expected_revision":"r17","kind":"liability","fields":{"book_id":"b1","account_id":"loan","principal_minor":"600","due_date":"2027-02-01"}}}"#
        func preview(_ text:String) throws -> PlanIntent {
            try PlanIntent(Data(text.utf8),names:aliases,grant:grant,device:device,journal:journal)
        }
        func post(_ day:String,_ rows:[Entry]) throws {
            let tx=try Posting(id:financeID(),business_date:day,entries:rows)
            let command=try Mutation(requestID:financeID(),bookID:journal.bookID,currency:.CNY,
                                     changes:[Revision(txID:tx.id,parent:nil,replacement:tx)])
            _=try journal.apply(command,sync:false)
        }
        try post("2026-12-01",[Entry("food",1000),Entry("card",-1000)])
        XCTAssertThrowsError(try preview(raw))
        let check=try Reconciliation(journal,account:"card",through:"2026-12-31",balance:"10.00")
        let checked=try Mutation(requestID:"checked",bookID:journal.bookID,currency:.CNY,changes:[],reconciliation:check)
        _=try journal.apply(checked,sync:false)
        let first=try preview(raw)
        _=try journal.apply(first.mutation,sync:false)
        XCTAssertThrowsError(try preview(raw.replacingOccurrences(of:"600",with:"100")))
        try post("2027-01-02",[Entry("card",100),Entry("bank",-100)])
        let later=raw.replacingOccurrences(of:"02-01",with:"03-01")
        XCTAssertThrowsError(try preview(later.replacingOccurrences(of:"600",with:"400")))
        let last=try preview(later.replacingOccurrences(of:"600",with:"300"))
        _=try journal.apply(last.mutation,sync:false)
        XCTAssertEqual(journal.ledger.transactions.count,2)
        XCTAssertEqual(journal.scheduleRequests?.count,2)
    }

    func testRulePriorityIsAnIntegerAndFundingComesFromTheHost() throws {
        var journal=try reconciled(100000)
        let aliases=BookingIntent.Aliases(book:"b1",revision:"r17",funding:["bank1":"bank"],categories:["food":"video"])
        let device=financeID()
        let grant=PlanAuthority(budgets:false,device:device,rule:.init(funding:"bank",parent:nil))
        let raw=#"{"tool":"finance.plan.prepare","arguments":{"expected_revision":"r17","kind":"rule","fields":{"book_id":"b1","rule":{"merchant":"合成商户","category_id":"food","priority":7}}}}"#
        func preview(_ text:String) throws -> PlanIntent {
            try PlanIntent(Data(text.utf8),names:aliases,grant:grant,device:device,journal:journal)
        }
        for value in ["0","10000","true","7.0","7e0","\"7\"","7,\"priority\":8","7,\"funding\":\"*\""] {
            XCTAssertThrowsError(try preview(raw.replacingOccurrences(of:":7}",with:":"+value+"}")))
        }
        let draft=try preview(raw)
        XCTAssertTrue(draft.detail.contains("合成商户"))
        XCTAssertTrue(journal.preferences.rules.isEmpty)
        _=try journal.apply(draft.mutation,sync:false)
        XCTAssertEqual(journal.preferences.rules.first?.funding,"bank")
        XCTAssertEqual(journal.preferences.rules.first?.priority,7)
        XCTAssertEqual(journal.ledger.transactions.count,1)
        XCTAssertThrowsError(try preview(raw))
    }

    func testPlanReferencesAreRestrictedToNativeInputs() throws {
        var journal=try reconciled(100000)
        let aliases=BookingIntent.Aliases(book:"b1",revision:"r17",funding:[:],categories:[:])
        let device=financeID()
        let scenario=CashScenario(id:financeID(),name:"出行",currency:.CNY,opening:"80",verified:true,
                                  months:[[.init(id:financeID(),kind:.expense,amount:"100",settled:false)],[]])
        var grant=PlanAuthority(budgets:false,device:device,reference:.scenario("s1",.init(scenario:scenario,parent:nil)))
        let raw=#"{"tool":"finance.plan.prepare","arguments":{"expected_revision":"r17","kind":"scenario","fields":{"book_id":"b1","assumptions_ref":"s1"}}}"#
        let freeze=#"{"tool":"finance.plan.prepare","arguments":{"expected_revision":"r17","kind":"report","fields":{"book_id":"b1","evidence_ref":"ev1"}}}"#
        func review(_ text:String) throws -> PlanIntent {
            try PlanIntent(Data(text.utf8),names:aliases,grant:grant,device:device,journal:journal)
        }
        XCTAssertThrowsError(try review(freeze))
        XCTAssertThrowsError(try review(raw.replacingOccurrences(of:"s1",with:"s2")))
        let first=try review(raw)
        XCTAssertTrue(first.detail.contains("结余 -20"))
        _=try journal.apply(first.mutation,sync:false)
        XCTAssertEqual(journal.scenarioHistory(scenario.id).count,1)
        grant.reference = .report("ev1",.init(month:"2026-12",display:.CNY))
        XCTAssertThrowsError(try review(raw))
        XCTAssertThrowsError(try review(freeze.replacingOccurrences(of:"ev1",with:"ev2")))
        let month=try review(freeze)
        XCTAssertTrue(month.detail.contains("2026-12"))
        _=try journal.apply(month.mutation,sync:false)
        XCTAssertEqual(journal.history.values.compactMap { $0.command.report }.count,1)
        XCTAssertEqual(journal.ledger.transactions.count,1)
    }

    func testGoalAuthorityKeepsReviewedAllocations() throws {
        struct Fixture:Decodable { let goal:String;let invalid:[String] }
        let url=try XCTUnwrap(Bundle.module.url(forResource:"goal-intent-v1",withExtension:"json"))
        let sample=try JSONDecoder().decode(Fixture.self,from:Data(contentsOf:url))
        var journal=try reconciled(100000)
        let aliases=BookingIntent.Aliases(book:"b1",revision:"r17",funding:[:],categories:[:])
        let device=financeID()
        var grant=PlanAuthority(budgets:false,device:device,
            goal:.init(statement:"statement",account:"bank",name:"下学期",parent:nil))
        func preview(_ raw:String) throws -> PlanIntent {
            try PlanIntent(Data(raw.utf8),names:aliases,grant:grant,device:device,journal:journal)
        }
        XCTAssertEqual(sample.invalid.count,13)
        for raw in sample.invalid { XCTAssertThrowsError(try preview(raw)) }
        XCTAssertTrue(try preview(sample.goal).detail.contains("初始分配 0"))
        let saved=try journal.savingsMutation(statement:"statement",goals:goals(30000))
        _=try journal.apply(saved,sync:false)
        XCTAssertThrowsError(try preview(sample.goal))
        let parent=try XCTUnwrap(journal.savingsReview(account:"bank").history.last)
        grant.goal = .init(statement:"statement",account:"bank",name:"下学期",parent:parent.revision)
        let plan=try preview(sample.goal)
        _=try journal.apply(plan.mutation,sync:false)
        let after=journal.savingsReview(account:"bank")
        let entries=try XCTUnwrap(after.history.last).goals
        XCTAssertEqual(Array(entries.dropLast()),parent.goals)
        XCTAssertEqual(entries.last?.allocated,0)
        XCTAssertEqual(entries.last?.target,80000)
        XCTAssertEqual(after.available,10000)
        XCTAssertThrowsError(try preview(sample.goal))
    }

    func testSavingsApprovalReplayReleaseAndInvalidation() async throws {
        struct Fixture: Decodable {
            let balance, released, oversubscribed, availableAfterRelease: String
            let goals: [[String:String]]
            let expected: [String:String]
        }
        let url = try XCTUnwrap(Bundle.module.url(forResource: "savings-v1", withExtension: "json"))
        let sample = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: url))
        let j = try reconciled(XCTUnwrap(Int64(sample.balance)))
        let actual = try sample.goals.map { row in
            SavingsGoal(id: try XCTUnwrap(row["id"]), name: try XCTUnwrap(row["name"]),
                        target: try XCTUnwrap(row["target"].flatMap(Int64.init)),
                        allocated: try XCTUnwrap(row["allocated"].flatMap(Int64.init)), due: try XCTUnwrap(row["due"]))
        }
        let result = try j.savingsMutation(statement: "statement", goals: actual)
        XCTAssertEqual(result.savings?.available, sample.expected["available"].flatMap(Int64.init))
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(financeID())
        defer { try? FileManager.default.removeItem(at: file) }
        let key = SymmetricKey(size: .bits256)
        let scope = FinanceSession.Scope(owner: "42", device: "d", session: "s", epoch: "1", generation: 1)
        let session = try FinanceSession(scope: scope, foreground: true, unlocked: true, writable: true)
        let service = FinanceService(isolated: j, file: file, session: session, testKey: key)
        XCTAssertThrowsError(try j.savingsMutation(statement: "statement", goals: goals(40001)))
        XCTAssertThrowsError(try j.savingsMutation(statement: "statement", goals: goals(0) + goals(0)))
        let draft = try await service.prepareSavings(statement: "statement", goals: goals(30000))
        XCTAssertEqual(draft.before, draft.after)
        XCTAssertEqual(draft.command.savings?.available, 10000)
        let receipt = try await service.confirmFromNativeView(draft)
        let duplicate = try await service.confirmFromNativeView(draft)
        XCTAssertEqual(receipt, duplicate)
        let release = try await service.prepareSavings(statement: "statement", goals: goals(0))
        _ = try await service.confirmFromNativeView(release)
        let box = try AES.GCM.SealedBox(combined: Data(contentsOf: file))
        let plain = try AES.GCM.open(box, using: key, authenticating: session.storageBinding)
        var restored = try JSONDecoder().decode(Journal.self, from: plain).verifiedReplay()
        let review = restored.savingsReview(account: "bank")
        XCTAssertEqual(review.available, 40000)
        XCTAssertEqual(review.history.count, 2)
        XCTAssertEqual(try restored.summary(), try j.summary())
        XCTAssertTrue(restored.pendingSeal.isEmpty)
        let void = Revision(txID: "initial", parent: restored.heads["initial"], replacement: nil)
        _ = try restored.apply(Mutation(requestID: financeID(), bookID: j.bookID, currency: .CNY,
                                        changes: [void]), sync: false)
        XCTAssertNil(restored.savingsReview(account: "bank").available)
        XCTAssertThrowsError(try restored.verifiedForecast(statement: "statement", through: "2027-06-30",
                                                           income: 0, extra: 0))
    }

    func testVerifiedScheduleAndIntermediateOverflow() throws {
        struct Fixture: Decodable { let opening, income, extra: String; let expected, skipFebruary: [String] }
        let url = try XCTUnwrap(Bundle.module.url(forResource: "verified-forecast-v1", withExtension: "json"))
        let sample = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: url))
        var j = try reconciled(XCTUnwrap(Int64(sample.opening)))
        let plan = MonthlyPlan(id: "subscription", version: "1", anchor: "2027-01-31", through: "2027-06-30",
                               currency: .CNY, minor: 10000, funding: "bank", target: "video",
                               reminderDevice: "device", leadDays: 1)
        var schedule = try PaymentSchedule(plan)
        func save(_ schedule: PaymentSchedule) throws {
            let revision = try j.scheduleRevision(schedule)
            _ = try j.apply(Mutation(requestID: financeID(), bookID: j.bookID, currency: .CNY,
                                     changes: [], schedule: revision), sync: false)
        }
        func forecast() throws -> [VerifiedMonth] {
            try j.verifiedForecast(statement: "statement", through: "2027-06-30", income: XCTUnwrap(Int64(sample.income)), extra: XCTUnwrap(Int64(sample.extra)))
        }
        try save(schedule)
        XCTAssertEqual(try forecast().map(\.closing), try sample.expected.map { try XCTUnwrap(Int64($0)) })
        try schedule.apply(.skip, original: "2027-02-28", in: j)
        try save(schedule)
        XCTAssertEqual(try forecast().map(\.closing), try sample.skipFebruary.map { try XCTUnwrap(Int64($0)) })
        try schedule.apply(.postpone("2027-04-02"), original: "2027-03-31", in: j)
        try save(schedule)
        XCTAssertEqual(try forecast().map(\.unpaid), [10000,0,0,20000,10000,10000])
        XCTAssertThrowsError(try j.verifiedForecast(statement: "statement", through: "2027-06-30",
                                                    income: .max, extra: .max))
        XCTAssertThrowsError(try j.verifiedForecast(statement: "statement", through: "2027-06-29",
                                                    income: 0, extra: 0))
    }
}
#endif
