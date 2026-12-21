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

    func testEncryptedInboxRestartMissingKeysAndAtomicProjection() async throws {
        let v = try Vector(), master = SymmetricKey(size: .bits256), content = SymmetricKey(size: .bits256)
        let device = financeID(), file = FileManager.default.temporaryDirectory.appendingPathComponent(financeID())
        let inbox = file.appendingPathExtension("inbox")
        defer { try? FileManager.default.removeItem(at: inbox) }
        func open(_ seed: Journal? = nil, owner: String = "42", epoch: String = "1",
                  local: SymmetricKey? = nil, writable: Bool = true) throws -> FinanceService {
            let scope = FinanceSession.Scope(owner: owner, device: device, session: financeID(), epoch: epoch, generation: 1)
            let access = try FinanceSession(scope: scope, foreground: true, unlocked: true, writable: writable)
            return FinanceService(isolated: seed ?? v.seed, file: file, session: access, testKey: local ?? master)
        }
        let service = try open()
        func seal(_ obj: Object) throws -> FinanceRecord {
            try FinanceRecord.seal(JSONSerialization.data(withJSONObject: obj),
                                                owner: "42", epoch: "1", version: "2", key: content)
        }
        let a = try seal(v.a), b = try seal(v.b)
        var manifest = v.manifest
        manifest["record_ids"] = [a.recordId, b.recordId]
        let records = try [seal(manifest), b, a, seal(manifest), seal(v.cancel), seal(altered(v.a, 5, "3801")), seal(v.manifest)]
        let deliveries = records.enumerated().map { i, record in
            return FinanceInbox.Delivery(cursor: String(i + 1), deviceId: device, recordId: record.recordId, envelope: record.envelope)
        }
        let page = FinanceInbox.Page(records: deliveries, nextCursor: "7", highWater: "7", hasMore: false)
        try await service.receivePage(scope: service.session.scope, after: "0", data: JSONEncoder().encode(page))
        func stage(_ target: FinanceService, _ cursor: Int64) async throws -> ImportBatchProjection.Status {
            try await target.stageImportRecord(scope: target.session.scope, cursor: cursor, keys: ["2": content])
        }
        do { _ = try await stage(service, 7); XCTFail() } catch FinanceError.invalid {}
        let start = try await stage(service, 1)
        XCTAssertEqual(start, .missing([0, 1]))
        let pending = try await stage(service, 2)
        XCTAssertEqual(pending, .missing([0]))
        await service.lock()
        let bytes = try Data(contentsOf: inbox)
        for fragment in [v.id, "3800", "import.commit", "food", "bank"] {
            XCTAssertNil(bytes.range(of: Data(fragment.utf8)))
        }
        let other = Journal(currency: .CNY, timezone: "Asia/Shanghai", accounts: v.seed.ledger.accounts, liquid: [])
        for bad in try [open(other), open(owner: "43"), open(epoch: "2"), open(local: SymmetricKey(size: .bits256))] {
            do { _ = try await bad.importProjection(scope: bad.session.scope); XCTFail() } catch {}
            do { _ = try await stage(bad, 3); XCTFail() } catch {}
        }
        let denied = try open(writable: false)
        do { _ = try await stage(denied, 3); XCTFail() } catch FinanceError.denied {}
        let next = try open()
        let state = try await next.importProjection(scope: next.session.scope)
        XCTAssertEqual(state.status(v.id), .missing([0]))
        XCTAssertTrue(state.journal.history.isEmpty)
        do { _ = try await next.stageImportRecord(scope: next.session.scope, cursor: 3, keys: [:]); XCTFail() } catch {}
        do { _ = try await stage(next, 5); XCTFail() } catch FinanceError.stale {}
        XCTAssertEqual(try Data(contentsOf: inbox), bytes)
        for cursor: Int64 in [3, 3, 4, 1, 2] {
            let result = try await stage(next, cursor)
            XCTAssertEqual(result, .committed)
        }
        let saved = try Data(contentsOf: inbox)
        do { _ = try await stage(next, 6); XCTFail() } catch {}
        next.session.revoke()
        do { _ = try await stage(next, 2); XCTFail() } catch FinanceError.locked {}
        do { _ = try await next.importProjection(scope: next.session.scope); XCTFail() } catch FinanceError.locked {}
        XCTAssertEqual(try Data(contentsOf: inbox), saved)
        let reader = try open(writable: false)
        let projection = try await reader.importProjection(scope: reader.session.scope)
        XCTAssertEqual(projection.journal.history.count, 1)
        XCTAssertEqual(try projection.journal.summary().expense, 6600)
        let active = try await reader.snapshot(), progress = try await reader.inboxSnapshot()
        XCTAssertEqual(progress.applied, 4)
        XCTAssertEqual(progress.received, 7)
        XCTAssertTrue(active.history.isEmpty && active.pendingSeal.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        try saved.dropLast().write(to: inbox)
        do { _ = try await reader.importProjection(scope: reader.session.scope); XCTFail() } catch {}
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
        XCTAssertEqual(try cancelled.consume(event(v.b)), .cancelled)
        XCTAssertThrowsError(try cancelled.consume(event(different)))
        var bad = v.b
        bad["digest"] = String(repeating: "0", count: 64)
        XCTAssertThrowsError(try cancelled.consume(event(bad)))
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

    func testManifestIDsBindActualOutOfOrderEnvelopes() throws {
        let v = try Vector(), ids = [financeID(), financeID()]
        var commit = v.manifest
        commit["record_ids"] = ids
        let manifest = try event(commit)
        for invalid in [[ids[0]], [ids[1], ids[1]], [ids[1], "invalid"], [v.id, ids[1]]] {
            var copy = commit
            copy["record_ids"] = invalid
            XCTAssertThrowsError(try event(copy))
        }
        var missing = v.manifest
        missing["batch_id"] = financeID()
        XCTAssertThrowsError(try event(missing))
        var projection = try ImportBatchProjection(seed: v.seed)
        XCTAssertEqual(try projection.consume(manifest), .missing([0, 1]))
        XCTAssertThrowsError(try projection.consume(event(v.b), recordID: ids[0]))
        XCTAssertEqual(try projection.consume(event(v.b), recordID: ids[1]), .missing([0]))
        XCTAssertThrowsError(try projection.consume(event(v.a)))
        XCTAssertEqual(try projection.consume(event(v.a), recordID: ids[0]), .committed)
        var before = try ImportBatchProjection(seed: v.seed)
        XCTAssertEqual(try before.consume(event(v.a), recordID: ids[1]), .waiting)
        XCTAssertThrowsError(try before.consume(manifest))
        XCTAssertTrue(before.journal.history.isEmpty)
    }
}
#endif
