import XCTest
@testable import FinanceCore

struct ClaimSample: Decodable {
    struct Claim: Decodable {
        let id: String
        let lines: [[String]]
        let documents: [String]
    }
    let currency: Currency
    let accounts: [String: AccountKind]
    let receivable: String
    let transactions: [Posting]
    let claims: [Claim]
    let links: [[String]]
    let expected: [[String: String]]

    static func load() throws -> Self {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "claims-v1", withExtension: "json"))
        return try JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
    }

    func journal(_ n: Int) throws -> Journal {
        var j = Journal(currency: currency, timezone: "Asia/Shanghai", accounts: accounts, liquid: ["bank"])
        let changes = transactions.prefix(n + 2).map { Revision(txID: $0.id, parent: nil, replacement: $0) }
        _ = try j.apply(Mutation(requestID: financeID(), bookID: j.bookID, currency: currency,
                                 changes: changes), sync: false)
        return j
    }

    func plan(_ n: Int) -> [ExpenseClaim] {
        claims.map { claim in
            ExpenseClaim(id: claim.id, receivable: receivable,
                         lines: claim.lines.map { .init(transaction: $0[0], minor: $0[1]) },
                         settlements: links.prefix(n).filter { $0[0] == claim.id }
                            .map { .init(transaction: $0[1], minor: $0[2]) },
                         documents: claim.documents)
        }
    }
}

final class ClaimTests: XCTestCase {
    func testSharedClaimTimeline() throws {
        let sample = try ClaimSample.load()
        XCTAssertEqual(sample.expected.count, 4)
        for (n, expected) in sample.expected.enumerated() {
            let j = try sample.journal(n)
            let balances = try j.claimBalances(sample.plan(n), available: ["d2"])
            let trip = try XCTUnwrap(balances["trip"])
            let other = try XCTUnwrap(balances["other"])
            XCTAssertEqual(String(trip.outstanding), expected["trip"])
            XCTAssertEqual(String(other.outstanding), expected["other"])
            XCTAssertEqual(String(try j.summary().expense), expected["expense"])
            XCTAssertEqual(trip.missingDocuments, ["d1"])
            XCTAssertFalse(trip.completeDocuments)
            XCTAssertTrue(other.completeDocuments)
            XCTAssertEqual(trip.personal, 0)
            XCTAssertEqual(trip.received, [0,50000,80000,80000][n])
            XCTAssertEqual(other.received, 0)
            XCTAssertEqual(other.personal, n == 3 ? 30000 : 0)
        }
    }

    func testGlobalAllocationLimitsAndStableReferences() throws {
        let sample = try ClaimSample.load()
        let j = try sample.journal(3)
        var claims = sample.plan(0)
        claims[0].lines[0] = .init(transaction: "a", minor: "70000")
        claims[1].lines.append(.init(transaction: "a", minor: "10000"))
        XCTAssertEqual(try j.claimBalances(claims)["other"]?.advanced, 40000)
        claims[1].lines[1] = .init(transaction: "a", minor: "10001")
        XCTAssertThrowsError(try j.claimBalances(claims))
        claims = sample.plan(1)
        claims[1].settlements = [.init(transaction: "r1", minor: "1")]
        XCTAssertThrowsError(try j.claimBalances(claims))
        claims = sample.plan(0)
        claims[1].settlements = [.init(transaction: "r1", minor: "30001")]
        XCTAssertThrowsError(try j.claimBalances(claims))
        claims[1].settlements = Array(repeating: .init(transaction: "r1", minor: "1"), count: 2)
        XCTAssertThrowsError(try j.claimBalances(claims))
        claims[1].settlements = [.init(transaction: "a", minor: "1")]
        XCTAssertThrowsError(try j.claimBalances(claims))
        claims = sample.plan(0)
        claims[0].documents = ["../file"]
        XCTAssertThrowsError(try j.claimBalances(claims))
        claims[0].documents = ["d1", "d1"]
        XCTAssertThrowsError(try j.claimBalances(claims))
        claims[0].documents = []
        XCTAssertFalse(try XCTUnwrap(j.claimBalances(claims)["trip"]).completeDocuments)
    }
}
