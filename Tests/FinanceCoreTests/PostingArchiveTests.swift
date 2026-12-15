#if FINANCE_ISOLATED_TESTS
import XCTest
@testable import FinanceCore

final class PostingArchiveTests: XCTestCase {
    private struct Sample: Decodable {
        struct Expected: Decodable {
            let balances: [String: String]
            let effective, history: Int
        }
        let user, epoch, book, key: String
        let operations: [Data]
        let archive: Data
        let accounts: [String: AccountKind]
        let refunds: [String: String]?
        let expected: Expected
    }

    private func interop(_ sample: Data, _ fresh: Data, _ variable: String,
                         checkInvalid: ((Data) throws -> Void)? = nil) throws -> [Data] {
        var archives = [sample, fresh]
        if let directory = ProcessInfo.processInfo.environment[variable] {
            let root = URL(fileURLWithPath: directory, isDirectory: true)

            let local = root.appendingPathComponent("mac.bin")
            if !FileManager.default.fileExists(atPath: local.path) {
                try fresh.write(to: local, options: .withoutOverwriting)
            } else {
                if let checkInvalid {
                    for i in 1...8 {
                        let file = root.appendingPathComponent("bad0\(i).bin")
                        try checkInvalid(Data(contentsOf: file))
                    }
                }
                for platform in ["mac", "ios", "android", "harmony", "windows", "linux"] {
                    archives.append(try Data(contentsOf: root.appendingPathComponent(platform + ".bin")))
                }
            }
        }
        return archives
    }

    func testVersionedReplay() throws {
        struct History: Decodable {
            struct Expected: Decodable {
                let active, sourceIndex, balances: [String: String]
                let conflicts: [String]
                let effective, history: Int
            }
            let pending: [String]
            let expected: Expected
        }
        let url = try XCTUnwrap(Bundle.module.url(forResource: "replay-v4", withExtension: "json"))
        let data = try Data(contentsOf: url)
        let v = try JSONDecoder().decode(Sample.self, from: data)
        let h = try JSONDecoder().decode(History.self, from: data)
        func read(_ bytes: Data) throws -> PostingArchive {
            try PostingArchive.open(bytes, material: v.key, owner: v.user, epoch: v.epoch, book: v.book,
                                    catalog: true, matched: true, versioned: true)
        }
        func write(_ rows: [Data], _ pending: [String]) throws -> Data {
            try PostingArchive(owner: v.user, epoch: v.epoch, book: v.book, history: rows, accounts: v.accounts,
                               refunds: v.refunds, pending: pending).seal(material: v.key)
        }
        let plain = try BackupContainer.open(v.archive, material: v.key)
        let fresh = try write(v.operations, h.pending)
        let archives = try interop(v.archive, fresh, "CONNOR_REPLAY_V4_INTEROP") { invalid in
            _ = try BackupContainer.open(invalid, material: v.key)
            XCTAssertThrowsError(try read(invalid))
        }
        for bytes in archives {
            XCTAssertEqual(try BackupContainer.open(bytes, material: v.key), plain)
            let view = try read(bytes)
            XCTAssertEqual(view.history, v.operations)
            XCTAssertEqual(view.history.count, h.expected.history)
            XCTAssertEqual(view.accounts, v.accounts)
            XCTAssertEqual(view.refunds, v.refunds)
            XCTAssertEqual(view.pending, h.pending)
            XCTAssertEqual(view.active, h.expected.active)
            XCTAssertEqual(view.active.count, h.expected.effective)
            XCTAssertEqual(view.sourceIndex, h.expected.sourceIndex)
            XCTAssertEqual(view.conflicts, Set(h.expected.conflicts))
            XCTAssertEqual(view.balances.mapValues { String($0) }, h.expected.balances)
            XCTAssertThrowsError(try PostingArchive.open(bytes, material: v.key, owner: v.user, epoch: v.epoch, book: v.book,
                                                         catalog: true, matched: true))
        }
        let reversed = try read(write(v.operations.reversed(), []))
        XCTAssertEqual(reversed.active, h.expected.active)
        XCTAssertEqual(reversed.conflicts, Set(h.expected.conflicts))
        XCTAssertEqual(reversed.sourceIndex, h.expected.sourceIndex)
        XCTAssertThrowsError(try write(v.operations, [financeID()]))
        XCTAssertThrowsError(try write(v.operations, h.pending.reversed()))
        XCTAssertThrowsError(try write(v.operations, h.pending + h.pending))
        let change = try XCTUnwrap(v.operations.first { String(decoding: $0, as: UTF8.self).contains("posting.revise") })
        XCTAssertThrowsError(try PostingDigests(json: change))
        XCTAssertThrowsError(try RecoveryPosting(change))
        XCTAssertThrowsError(try write([change], []))
        XCTAssertThrowsError(try write(v.operations + [change], []))
    }

    func testMatchedRefunds() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "replay-v3", withExtension: "json"))
        let v = try JSONDecoder().decode(Sample.self, from: Data(contentsOf: url))
        let links = try XCTUnwrap(v.refunds)
        func read(_ data: Data) throws -> PostingArchive {
            try PostingArchive.open(data, material: v.key, owner: v.user, epoch: v.epoch, book: v.book,
                                    catalog: true, matched: true)
        }
        func write(_ rows: [Data], _ refunds: [String: String]) throws -> Data {
            try PostingArchive(owner: v.user, epoch: v.epoch, book: v.book, history: rows, accounts: v.accounts,
                               refunds: refunds).seal(material: v.key)
        }
        let plain = try BackupContainer.open(v.archive, material: v.key)
        let fresh = try write(v.operations, links)
        let archives = try interop(v.archive, fresh, "CONNOR_REPLAY_V3_INTEROP") { invalid in
            _ = try BackupContainer.open(invalid, material: v.key)
            XCTAssertThrowsError(try read(invalid))
        }
        for bytes in archives {
            XCTAssertEqual(try BackupContainer.open(bytes, material: v.key), plain)
            let view = try read(bytes)
            XCTAssertEqual(view.refunds, links)
            XCTAssertEqual(view.history, v.operations)
            XCTAssertEqual(view.history.count, v.expected.history)
            XCTAssertEqual(view.sources.count, v.expected.effective)
            XCTAssertEqual(view.accounts, v.accounts)
            XCTAssertEqual(view.balances.mapValues { String($0) }, v.expected.balances)
            XCTAssertThrowsError(try PostingArchive.open(bytes, material: v.key, owner: v.user, epoch: v.epoch, book: v.book, catalog: true))
        }
        let ids = try v.operations.map { try RecoveryPosting($0).wire.entity_id }
        XCTAssertEqual(try read(write([v.operations[1]], [:])).refunds, [:])
        XCTAssertThrowsError(try write(v.operations, [:]))
        for target in [ids[0], ids[4], ids[8], ids[9], financeID()] {
            var invalid = links
            invalid[ids[0]] = target
            XCTAssertThrowsError(try write(v.operations, invalid))
        }
        let text = String(decoding: plain, as: UTF8.self)
        let row = "\(ids[0])=\(ids[3])\n"
        for replacement in [row + row, "", "\(ids[9])=\(ids[3])\n"] {
            let changed = Data(text.replacingOccurrences(of: row, with: replacement).utf8)
            XCTAssertThrowsError(try read(BackupContainer.seal(changed, material: v.key)))
        }
        for entries in [[["bank","1301"],["food","-1301"]], [["salary","800"],["food","-800"]],
                        [["bank","700"],["food","-800"],["shopping","100"]]] {
            var rows = v.operations
            var object = try XCTUnwrap(JSONSerialization.jsonObject(with: rows[0]) as? [String: Any])
            var body = try XCTUnwrap(object["body"] as? [String: Any])
            body["entries"] = entries
            object["body"] = body
            rows[0] = try JSONSerialization.data(withJSONObject: object)
            XCTAssertThrowsError(try write(rows, links))
        }
    }

    func testCatalogReplay() throws {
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
        for bytes in try interop(v.archive, fresh, "CONNOR_REPLAY_INTEROP") {
            XCTAssertEqual(try BackupContainer.open(bytes, material: v.key), plain)
            let view = try read(bytes)
            XCTAssertNil(view.refunds)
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
