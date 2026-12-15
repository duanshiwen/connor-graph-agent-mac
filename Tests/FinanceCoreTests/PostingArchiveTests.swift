#if FINANCE_ISOLATED_TESTS
import XCTest
@testable import FinanceCore

final class PostingArchiveTests: XCTestCase {
    func testCatalogReplay() throws {
        struct Sample: Decodable {
            struct Expected: Decodable {
                let balances: [String: String]
                let effective, history: Int
            }
            let user, epoch, book, key: String
            let operations: [Data]
            let archive: Data
            let accounts: [String: AccountKind]
            let expected: Expected
        }
        let url = try XCTUnwrap(Bundle.module.url(forResource: "replay-v2", withExtension: "json"))
        let v = try JSONDecoder().decode(Sample.self, from: Data(contentsOf: url))
        func read(_ archive: Data) throws -> PostingArchive {
            try PostingArchive.open(archive, material: v.key, owner: v.user, epoch: v.epoch, book: v.book, catalog: true)
        }
        func write(_ accounts: [String: AccountKind]) throws -> Data {
            try PostingArchive(owner: v.user, epoch: v.epoch, book: v.book, history: v.operations,
                               accounts: accounts).seal(material: v.key)
        }
        let fresh = try write(v.accounts)
        let plain = try BackupContainer.open(v.archive, material: v.key)
        XCTAssertEqual(try BackupContainer.open(fresh, material: v.key), plain)
        XCTAssertNotEqual(fresh, v.archive)
        var archives = [v.archive, fresh]
        if let directory = ProcessInfo.processInfo.environment["CONNOR_REPLAY_INTEROP"] {
            let root = URL(fileURLWithPath: directory, isDirectory: true)

            let local = root.appendingPathComponent("mac.bin")
            if !FileManager.default.fileExists(atPath: local.path) {
                try fresh.write(to: local, options: .withoutOverwriting)
            } else {
                for platform in ["mac", "ios", "android", "harmony", "windows", "linux"] {
                    archives.append(try Data(contentsOf: root.appendingPathComponent(platform + ".bin")))
                }
            }
        }
        for bytes in archives {
            XCTAssertEqual(try BackupContainer.open(bytes, material: v.key), plain)
            let view = try read(bytes)
            XCTAssertEqual(view.history, v.operations)
            XCTAssertEqual(view.history.count, v.expected.history)
            XCTAssertEqual(view.sources.count, v.expected.effective)
            XCTAssertEqual(view.accounts, v.accounts)
            XCTAssertEqual(view.balances.mapValues { String($0) }, v.expected.balances)
            XCTAssertThrowsError(try PostingArchive.open(bytes, material: v.key, owner: v.user, epoch: v.epoch, book: v.book))
        }
        XCTAssertThrowsError(try write([:]))
        XCTAssertThrowsError(try write(v.accounts.filter { $0.key != "cash" }))
        let text = String(decoding: plain, as: UTF8.self)
        for row in ["bank=income", "bank=asset\nbank=asset", "zzz=asset", "bank=asset\r",
                    "cash=asset\nbank=asset", "00000000-0000-3000-8000-000000000101=asset"] {
            let changed = Data(text.replacingOccurrences(of: "bank=asset", with: row).utf8)
            XCTAssertNotEqual(changed, plain)
            XCTAssertThrowsError(try read(BackupContainer.seal(changed, material: v.key)))
        }
    }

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
