#if FINANCE_ISOLATED_TESTS
import XCTest
@testable import FinanceCore

final class PostingSearchTests: XCTestCase {
    private struct Base: Decodable {
        let accounts: [String: AccountKind]
        let transactions: [Posting]
    }

    private func apply(_ book: inout Journal, _ changes: [Revision]) throws -> String {
        try book.apply(Mutation(requestID: financeID(), bookID: book.bookID, currency: .CNY, changes: changes), sync: false)
    }

    func testProtectedVersionResultsAndStaleReversal() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "budgets-v1", withExtension: "json"))
        let base = try JSONDecoder().decode(Base.self, from: Data(contentsOf: url))
        var book = Journal(currency: .CNY, timezone: "Asia/Shanghai", accounts: base.accounts, liquid: ["bank"])
        let created = try apply(&book, base.transactions.map { Revision(txID: $0.id, parent: nil, replacement: $0) })
        let snapshot = try XCTUnwrap(PostingSearch().results(in: book).first)
        let command = try snapshot.reversal(in: book)
        let replacement = try Posting(id: base.transactions[2].id, business_date: "2024-03-02",
                                      entries: [Entry("food", 3000), Entry("shopping", 16000), Entry("bank", -19000)])
        let edited = try apply(&book, [Revision(txID: replacement.id, parent: created, replacement: replacement)])
        XCTAssertThrowsError(try snapshot.reversal(in: book))
        XCTAssertThrowsError(try book.apply(command, sync: false))
        let revoked = try apply(&book, [Revision(txID: base.transactions[1].id, parent: created, replacement: nil)])
        book = try book.verifiedReplay()
        let before = try book.summary()
        XCTAssertEqual(try PostingSearch(status: .active).results(in: book).count, 2)
        let feb = try PostingSearch(from: "2024-02-01", until: "2024-03-01").results(in: book)
        XCTAssertEqual(feb.count, 1)
        XCTAssertTrue(feb[0].revoked)
        XCTAssertEqual(feb[0].versions.map(\.id), [created, revoked])
        XCTAssertNil(feb[0].versions.last?.replacement)
        XCTAssertThrowsError(try feb[0].reversal(in: book))
        XCTAssertEqual(try PostingSearch(status: .revoked, originalID: base.transactions[0].id).results(in: book).map(\.id),
                       feb.map(\.id))
        let found = try PostingSearch(account: "bank", category: "shopping", minimum: "19000", maximum: "19000").results(in: book)
        XCTAssertEqual(found.count, 1)
        XCTAssertEqual(found[0].debit, 19000)
        XCTAssertEqual(found[0].versions.map(\.id), [created, edited])
        XCTAssertEqual(found[0].versions.compactMap(\.replacement), [base.transactions[2], replacement])
        XCTAssertTrue(try PostingSearch(minimum: "20000").results(in: book).isEmpty)
        XCTAssertEqual(try book.summary(), before)
    }

    func testExactSourceDateTieAndBounds() throws {
        var book = Journal(currency: .CNY, timezone: "Asia/Shanghai", accounts: ["bank": .asset, "food": .expense], liquid: ["bank"])
        let changes = try ["b", "A"].map { id in
            let tx = try Posting(id: id, business_date: "2024-01-02", entries: [Entry("food", 1), Entry("bank", -1)], strong_key: "key-" + id)
            return Revision(txID: id, parent: nil, replacement: tx)
        }
        _ = try apply(&book, changes)
        XCTAssertEqual(try PostingSearch().results(in: book).map(\.id), ["A", "b"])
        XCTAssertEqual(try PostingSearch(strongKey: "key-b").results(in: book).map(\.id), ["b"])
        XCTAssertTrue(try PostingSearch(strongKey: "key").results(in: book).isEmpty)
        for value in ["0", "01", "1.2", "-1", "9223372036854775808"] {
            XCTAssertThrowsError(try PostingSearch(minimum: value).results(in: book))
        }
        XCTAssertThrowsError(try PostingSearch(minimum: "2", maximum: "1").results(in: book))
        XCTAssertThrowsError(try PostingSearch(from: "2024-02-30").results(in: book))
    }
}
#endif
