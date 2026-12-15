import XCTest
@testable import FinanceCore

final class BackupReplayTests: XCTestCase {
    func testOrderedReplayRejectsInconsistentProjection() throws {
        let fixture = try ClaimSample.load()
        var journal = try fixture.journal(3)
        let plan = try journal.claimRevision(fixture.plan(3))
        _ = try journal.apply(Mutation(requestID: financeID(), bookID: journal.bookID, currency: .CNY,
                                       changes: [], claims: plan), sync: false)
        let undo = Revision(txID: "r2", parent: journal.heads["r2"], replacement: nil)
        _ = try journal.apply(Mutation(requestID: financeID(), bookID: journal.bookID, currency: .CNY,
                                       changes: [undo]), sync: true)
        let replay = try journal.verifiedReplay()
        XCTAssertEqual(replay.pendingSeal, journal.pendingSeal)
        XCTAssertEqual(try replay.currentClaims().balances["trip"]?.outstanding, 30000)
        var body = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(journal)) as? [String: Any])
        for (field, replacement) in [("heads", [:] as Any), ("pendingSeal", ["unknown"] as Any)] {
            var changed = body
            changed[field] = replacement
            let altered = try JSONDecoder().decode(Journal.self, from: JSONSerialization.data(withJSONObject: changed))
            XCTAssertThrowsError(try altered.verifiedReplay())
        }
        var history = try XCTUnwrap(body["history"] as? [String: [String: Any]])
        for key in Array(history.keys) { history[key]?["sequence"] = 1 }
        body["history"] = history
        let unordered = try JSONDecoder().decode(Journal.self, from: JSONSerialization.data(withJSONObject: body))
        XCTAssertThrowsError(try unordered.verifiedReplay())
        journal.ledger.transactions.removeAll()
        XCTAssertThrowsError(try journal.verifiedReplay())
    }
}
