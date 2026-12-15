#if FINANCE_ISOLATED_TESTS
import XCTest
@testable import FinanceCore

final class PostingArchiveTests: XCTestCase {
    private struct Vector: Decodable {
        struct Expected: Decodable {
            let food, bank: String
            let effective, history: Int
        }
        let user, epoch, book, key: String
        let operations: [Data]
        let archive: Data
        let expected: Expected
    }

    func testPortableReplay() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "replay-v1", withExtension: "json"))
        let v = try JSONDecoder().decode(Vector.self, from: Data(contentsOf: url))
        func read(_ archive: Data) throws -> PostingArchive {
            try PostingArchive.open(archive, material: v.key, owner: v.user, epoch: v.epoch, book: v.book)
        }
        XCTAssertThrowsError(try PostingArchive(owner: "9223372036854775808", epoch: v.epoch, book: v.book, history: v.operations))
        let view = try read(v.archive)
        XCTAssertEqual(view.history, v.operations)
        XCTAssertEqual(view.history.count, v.expected.history)
        XCTAssertEqual(view.sources.count, v.expected.effective)
        XCTAssertEqual(view.sources.values.first?.operationID, try RecoveryPosting(v.operations[0]).wire.op_id)
        XCTAssertEqual(view.balances["food"], Int64(v.expected.food))
        XCTAssertEqual(view.balances["bank"], Int64(v.expected.bank))
        let fresh = try view.seal(material: v.key)
        XCTAssertNotEqual(fresh, v.archive)
        XCTAssertEqual(try read(fresh).history, v.operations)
        XCTAssertThrowsError(try read(fresh.dropLast()))
        XCTAssertThrowsError(try PostingArchive.open(fresh, material: v.key, owner: v.user, epoch: "2", book: v.book))
        XCTAssertThrowsError(try PostingArchive.open(fresh, material: BackupContainer.newRecoveryMaterial(),
                                                     owner: v.user, epoch: v.epoch, book: v.book))
        let plain = try BackupContainer.open(fresh, material: v.key)
        for malformed in [plain.dropLast(), plain + Data([10]), plain + Data("AA==\r\n".utf8)] {
            XCTAssertThrowsError(try read(BackupContainer.seal(malformed, material: v.key)))
        }
        func write(_ history: [Data]) throws -> Data {
            try PostingArchive(owner: v.user, epoch: v.epoch, book: v.book, history: history).seal(material: v.key)
        }
        XCTAssertThrowsError(try write([]))
        XCTAssertThrowsError(try write([v.operations[0], v.operations[0]]))
        let text = String(decoding: v.operations[1], as: UTF8.self)
        for (from, to) in [("2024-02-29", "2024-02-28"), ("bank", "cash"), ("3800", "03800"),
                           ("-3800", "-3801"), ("CNY", "USD"), ("note", "other")] {
            let changed = Data(text.replacingOccurrences(of: from, with: to).utf8)
            XCTAssertThrowsError(try write([v.operations[0], changed]))
        }
    }
}
#endif
