import XCTest
import Foundation
#if canImport(CryptoKit)
import CryptoKit
#endif
@testable import FinanceCore

final class JournalTests: XCTestCase {
    private var sample: Journal {
        Journal(currency: .CNY, timezone: "Asia/Shanghai",
                accounts: ["bank": .asset, "food": .expense, "card": .liability], liquid: ["bank"])
    }

    func testCorrectionReversalAndRetry() throws {
        var j = sample
        let book = j.bookID
        func mutation(_ parent: String?, _ amount: Int64?) throws -> Mutation {
            let new = try amount.map { n in
                try Posting(id: "lunch", business_date: "2026-12-13",
                            entries: [Entry("food", n), Entry("bank", -n)])
            }
            return Mutation(requestID: financeID(), bookID: book, currency: .CNY,
                            changes: [Revision(txID: "lunch", parent: parent, replacement: new)])
        }
        let original = try mutation(nil, 3800)
        let first = try j.apply(original, sync: true)
        XCTAssertEqual(try j.apply(original, sync: true), first)
        XCTAssertEqual(j.pendingSeal.count, 1)
        let next = try j.apply(mutation(first, 3000), sync: true)
        XCTAssertThrowsError(try j.apply(mutation(first, nil), sync: true))
        XCTAssertEqual(try j.summary().expense, 3000)
        let reverse = try j.apply(mutation(next, nil), sync: true)
        XCTAssertEqual(try j.summary().expense, 0)
        _ = try j.apply(mutation(reverse, 3000), sync: true)
        let reopened = try JSONDecoder().decode(Journal.self, from: JSONEncoder().encode(j))
        XCTAssertEqual(try reopened.summary().expense, 3000)
        XCTAssertEqual(reopened.history.count, 4)
        XCTAssertEqual(reopened.pendingSeal.count, 4)
        var other = sample
        XCTAssertThrowsError(try other.apply(original, sync: false))
        XCTAssertEqual(try other.summary().expense, 0)
    }

    func testOrphanRefund() throws {
        let t = try Posting(id: "refund", business_date: "2026-12-13",
                            entries: [Entry("bank", 1), Entry("food", -1)])
        XCTAssertThrowsError(try t.validate(sample.ledger.accounts))
    }

    #if canImport(CryptoKit)
    func testCSV() throws {
        let key = SymmetricKey(data: Data(0..<32))
        var j = sample
        let bytes = Data("day,amount,debit,credit,note\r\n2026-12-13,38,food,bank,\"a,b\"\r\n2026-12-13,38,food,bank,ok\r\n2026-13-01,1,food,bank,bad\r\n".utf8)
        let mapping = StatementCSV.Mapping(date: "day", amount: "amount", debit: "debit", credit: "credit")
        let p = try StatementCSV.preview(bytes, mapping: mapping, journal: j, sourceKey: key)
        XCTAssertEqual(p.fileHash, "d73b4b118d1641378551cbe90ee1da59cf638871b5977ef169384bfa95eadbeb")
        let posting = try XCTUnwrap(p.command.changes.first?.replacement)
        XCTAssertEqual(posting.strong_key, "249df07ab83be767e75c94d8949285b3875129ef4c8df369fd8b754eb7d7d1d9")
        let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(posting)) as? [String: Any]
        XCTAssertEqual(json?["strong_key"] as? String, posting.strong_key)
        XCTAssertNil(json?["source_key"])
        XCTAssertThrowsError(try StatementCSV.preview(bytes, mapping: mapping, journal: j, sourceKey: SymmetricKey(size: .bits128)))
        let injected = Data("day,amount,debit,credit,note\n2026-12-13,1,food,bank, =1+1".utf8)
        XCTAssertEqual(try StatementCSV.preview(injected, mapping: mapping, journal: j, sourceKey: key).invalid, [2])
        XCTAssertEqual(p.total, 3)
        XCTAssertEqual(p.invalid, [4])
        _ = try j.apply(p.command, sync: false)
        XCTAssertEqual(try j.summary().expense, 7600)
        let retry = try StatementCSV.preview(bytes, mapping: mapping, journal: j, sourceKey: key)
        XCTAssertEqual(retry.duplicates, [2, 3])
        XCTAssertTrue(retry.command.changes.isEmpty)
    }
    #endif

    func testCSVInjectionAndEncoding() throws {
        let unsafe = ["=cmd", " +cmd", "\t-cmd", "\r@cmd"]
        let output = StatementCSV.export([unsafe])
        XCTAssertTrue(output.suffix(2).elementsEqual([13, 10]))
        XCTAssertEqual(try StatementCSV.rows(output), [unsafe.map { "'" + $0 }])
        XCTAssertThrowsError(try StatementCSV.rows(Data([0xff])))
        XCTAssertThrowsError(try StatementCSV.rows(Data("\"open".utf8)))
        XCTAssertEqual(try StatementCSV.rows(StatementCSV.export([[" =cmd", "a\"b"]])), [["' =cmd", "a\"b"]])
    }
}
