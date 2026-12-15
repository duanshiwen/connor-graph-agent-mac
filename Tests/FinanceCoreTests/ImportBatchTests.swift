#if FINANCE_ISOLATED_TESTS
import CryptoKit
import XCTest
@testable import FinanceCore

final class ImportBatchTests: XCTestCase, @unchecked Sendable {
    typealias Object = [String: Any]
    struct Vector {
        let a, b, manifest, cancel: Object
        let seed: Journal
        let id: String

        init() throws {
            let url = try XCTUnwrap(Bundle.module.url(forResource: "import-batch-v1", withExtension: "json"))
            let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? Object)
            let parts = try XCTUnwrap(root["parts"] as? [Object])
            a = parts[0]
            b = parts[1]
            manifest = try XCTUnwrap(root["manifest"] as? Object)
            cancel = try XCTUnwrap(root["cancel"] as? Object)
            id = try XCTUnwrap(parts[0]["batch_id"] as? String)
            seed = Journal(currency: .CNY, timezone: "Asia/Shanghai", accounts: ["food": .expense, "bank": .asset],
                           liquid: ["bank"], bookID: try XCTUnwrap(parts[0]["book_id"] as? String))
        }
    }

    private func event(_ value: Object) throws -> ImportBatchEvent {
        try ImportBatchEvent(JSONSerialization.data(withJSONObject: value))
    }

    private func altered(_ obj: Object, _ field: Int, _ replacement: String) throws -> Object {
        var changed = obj
        var rows = try XCTUnwrap(changed["rows"] as? [[String]])
        rows[0][field] = replacement
        changed["rows"] = rows
        changed["digest"] = SHA256.hash(data: try JSONEncoder().encode(rows)).map { String(format: "%02x", $0) }.joined()
        return changed
    }

    func testOutOfOrderAndDuplicateCommit() throws {
        let v = try Vector()
        for order in [[v.manifest, v.b, v.a], [v.b, v.manifest, v.a], [v.a, v.b, v.manifest]] {
            var batch = try ImportBatchProjection(seed: v.seed)
            for (i, obj) in order.enumerated() {
                let part = try event(obj)
                let status = try batch.consume(part)
                XCTAssertEqual(try batch.consume(part), status)
                if i < 2 {
                    XCTAssertTrue(batch.journal.history.isEmpty && batch.journal.ledger.transactions.isEmpty)
                }
            }
            XCTAssertEqual(batch.status(v.id), .committed)
            XCTAssertEqual(batch.journal.ledger.transactions.count, 3)
            XCTAssertEqual(batch.journal.history.count, 1)
            let statement = try batch.journal.verifiedReplay().summary()
            XCTAssertEqual(statement.expense, 6600)
            XCTAssertEqual(statement.balances["bank"], -6600)
            XCTAssertTrue(batch.journal.pendingSeal.isEmpty)
            XCTAssertThrowsError(try batch.consume(event(v.cancel)))
            XCTAssertThrowsError(try batch.consume(event(altered(v.b, 5, "1601"))))
            XCTAssertEqual(try batch.journal.summary(), statement)
        }
    }

    func testCancelAndConflictsNeverExposeRows() throws {
        let v = try Vector()
        var batch = try ImportBatchProjection(seed: v.seed)
        XCTAssertEqual(try batch.consume(event(v.a)), .waiting)
        let rows = try XCTUnwrap(v.a["rows"] as? [[String]])
        for i in [0, 2] { XCTAssertThrowsError(try batch.consume(event(altered(v.b, i, rows[0][i])))) }
        XCTAssertThrowsError(try batch.consume(event(altered(v.b, 3, "bank"))))
        XCTAssertThrowsError(try batch.consume(event(altered(v.b, 3, "other"))))
        XCTAssertThrowsError(try batch.consume(event(altered(v.b, 5, String(Int64.max)))))
        var different = v.b
        different["command_id"] = financeID()
        XCTAssertThrowsError(try batch.consume(event(different)))
        var cancelled = batch
        XCTAssertEqual(try cancelled.consume(event(v.cancel)), .cancelled)
        XCTAssertEqual(try cancelled.consume(event(v.cancel)), .cancelled)
        XCTAssertThrowsError(try cancelled.consume(event(v.b)))
        XCTAssertThrowsError(try cancelled.consume(event(v.manifest)))
        XCTAssertEqual(try batch.consume(event(v.manifest)), .missing([1]))
        XCTAssertThrowsError(try batch.consume(event(v.cancel)))
        XCTAssertThrowsError(try batch.consume(event(altered(v.b, 5, "1201"))))
        XCTAssertEqual(batch.status(v.id), .missing([1]))
        XCTAssertTrue(batch.journal.history.isEmpty && cancelled.journal.history.isEmpty)
    }

    func testStrictWireBoundsAndDuplicateKeys() throws {
        let v = try Vector()
        for (field, value) in [("schema_version", "01"), ("currency", "USD"), ("unknown", "1"),
                                ("index", "100"), ("digest", String(repeating: "0", count: 64)), ("book_id", v.id)] {
            var bad = v.a
            bad[field] = value
            XCTAssertThrowsError(try event(bad))
        }
        for (field, value) in [(0, "abc"), (1, "2024-02-30"), (2, String(repeating: "A", count: 64)),
                               (3, "a/b"), (4, String(repeating: "x", count: 65)), (5, "-1"), (5, "01"),
                               (5, "0"), (5, "9223372036854775808")] {
            XCTAssertThrowsError(try event(altered(v.b, field, value)))
        }
        let raw = try JSONSerialization.data(withJSONObject: v.cancel)
        XCTAssertThrowsError(try ImportBatchEvent(Data(#"{"\u006bind":"import.cancel","#.utf8) + raw.dropFirst()))
        var malformed = v.manifest
        malformed["total"] = 6600
        XCTAssertThrowsError(try event(malformed))
        malformed["total"] = "6601"
        XCTAssertThrowsError(try event(malformed))
        malformed = v.manifest
        malformed["count"] = "03"
        XCTAssertThrowsError(try event(malformed))
        XCTAssertThrowsError(try ImportBatchEvent(Data(repeating: 32, count: (1 << 20) + 1)))
    }
}
#endif
