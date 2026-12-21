import XCTest
@testable import FinanceCore

final class InvestmentTests: XCTestCase {
    private let key = HoldingKey(account: "broker", instrument: "synthetic", currency: .CNY)
    private var journal = Journal(currency: .CNY, timezone: "Asia/Shanghai",
                                  accounts: ["broker": .asset, "cash": .asset, "gain": .income], liquid: ["cash"])
    private var parent: String?

    private func add(_ trade: Trade?, price: Holding.Price? = nil) throws {
        let item = Investment(key: key, scale: 0, cash: "cash", income: "gain", trade: trade,
                              quote: price, parent: parent)
        let command = try journal.investmentMutation(item, request: trade?.id ?? financeID())
        var forged = command
        forged.bankEvidence = []
        XCTAssertThrowsError(try journal.apply(forged, sync: false))
        XCTAssertThrowsError(try journal.apply(command, sync: true))
        parent = try journal.apply(command, sync: false)
        let retry = try journal.apply(command, sync: false)
        XCTAssertEqual(retry, parent)
        journal = try JSONDecoder().decode(Journal.self, from: JSONEncoder().encode(journal)).verifiedReplay()
    }

    func testCycle() throws {
        struct Cycle: Decodable { let events: [Trade]; let cost, realized: [String] }
        let url = try XCTUnwrap(Bundle.module.url(forResource: "portfolio-cycle-v1", withExtension: "json"))
        let cycle = try JSONDecoder().decode(Cycle.self, from: Data(contentsOf: url))
        for (index, event) in cycle.events.enumerated() {
            try add(event)
            let statement = try journal.summary()
            XCTAssertEqual(statement.balances["broker"], Int64(cycle.cost[index]))
            XCTAssertEqual(statement.income, Int64(cycle.realized[index]))
            XCTAssertEqual(statement.expense, 0)
        }
        XCTAssertEqual(try journal.summary().cashFlow, 16)
        let recovery = try BackupSummary(journal: journal.verifiedReplay(), sourceAvailable: false, epoch: "1", olderEpoch: false)
        XCTAssertEqual(recovery.timeline.map(\.action), ["买入", "买入", "卖出", "卖出", "卖出"])
        XCTAssertEqual(recovery.positions.first?.realized, 16)
        XCTAssertFalse(recovery.costMismatch)
        let edit = Mutation(requestID: financeID(), bookID: journal.bookID, currency: .CNY,
                            changes: [.init(txID: "r1", parent: journal.heads["r1"], replacement: nil)])
        XCTAssertThrowsError(try journal.apply(edit, sync: false))
    }

    func testMonthAndOversell() throws {
        let events = try HoldingSample.load().events
        XCTAssertThrowsError(try add(events[1]))
        for event in events.prefix(3) { try add(event) }
        let inputs = MonthReport.Inputs(month: "2024-02", display: .CNY)
        XCTAssertNil(try journal.monthReport(inputs).translatedClosing)
        try add(nil, price: .init(date: "2024-02-29", source: "manual", minor: 1200))
        try add(events[3])
        let report = try journal.monthReport(inputs)
        XCTAssertEqual(report.translatedClosing, 2000)
        XCTAssertEqual(report.portfolio.values.first?.dividends, 300)
        XCTAssertEqual(report.portfolio.values.first?.realized, 620)
        XCTAssertEqual(try journal.summary().income, 1900)
        XCTAssertEqual(try journal.summary().expense, 0)
    }
}
