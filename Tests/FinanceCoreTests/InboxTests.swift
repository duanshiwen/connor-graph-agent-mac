#if FINANCE_ISOLATED_TESTS
import CryptoKit
import XCTest
@testable import FinanceCore

final class InboxTests: XCTestCase, @unchecked Sendable {
    private let file = FileManager.default.temporaryDirectory.appendingPathComponent(financeID())
    private var url: URL { file.appendingPathExtension("inbox") }
    private let local = SymmetricKey(size: .bits256)
    private let transport = SymmetricKey(size: .bits256)
    private let device = financeID()

    private func open(owner: String = "42", epoch: String = "1", generation: UInt64 = 1) throws -> FinanceService {
        let scope = FinanceSession.Scope(owner: owner, device: device, session: "s", epoch: epoch, generation: generation)
        let access = try FinanceSession(scope: scope, foreground: true, unlocked: true, writable: true)
        let journal = Journal(currency: .CNY, timezone: "Asia/Shanghai", accounts: [:], liquid: [])
        return FinanceService(isolated: journal, file: file, session: access, testKey: local)
    }

    private func row(_ index: Int, version: String = "1") throws -> FinanceInbox.Delivery {
        let record = try FinanceRecord.seal(Data("synthetic".utf8), owner: "42", epoch: "1",
                                            version: version, key: transport)
        return .init(cursor: String(index), deviceId: device, recordId: record.recordId, envelope: record.envelope)
    }

    private func page(_ rows: [FinanceInbox.Delivery], next: Int, high: Int) throws -> Data {
        try JSONEncoder().encode(FinanceInbox.Page(records: rows, nextCursor: String(next),
                                                   highWater: String(high), hasMore: next < high))
    }

    func testResumableProjection() async throws {
        defer { try? FileManager.default.removeItem(at: url) }
        let seed = Journal(currency: .CNY, timezone: "Asia/Shanghai",
                           accounts: ["bank": .asset, "food": .expense], liquid: ["bank"])
        let parent = financeID()
        func posting(_ id: String, dependencies: [String]) throws -> Data {
            let body: [String: Any] = ["currency": "CNY", "business_date": "2024-02-29",
                                       "entries": [["food", "100"], ["bank", "-100"]]]
            let tx = financeID()
            let operation: [String: Any] = ["schema_version": "1", "rules_version": "1", "kind": "posting.create",
                                            "book_id": seed.bookID, "entity_id": tx, "affected_ids": [tx],
                                            "op_id": id, "command_id": financeID(), "dependencies": dependencies,
                                            "parents": [], "body": body]
            return try JSONSerialization.data(withJSONObject: operation)
        }
        func delivery(_ cursor: String, version: String, raw: Data) throws -> FinanceInbox.Delivery {
            let record = try FinanceRecord.seal(raw, owner: "42", epoch: "1", version: version, key: transport)
            return .init(cursor: cursor, deviceId: device, recordId: record.recordId, envelope: record.envelope)
        }
        let a = try delivery("1", version: "1", raw: posting(financeID(), dependencies: [parent]))
        let main = try posting(parent, dependencies: [])
        let b = try delivery("2", version: "2", raw: main)
        let c = try delivery("3", version: "1", raw: posting(financeID(), dependencies: []))
        let first = try open()
        try await first.receivePage(scope: first.session.scope, after: "0", data: page([a,b,c], next: 3, high: 4))
        try await first.recoverPostings(scope: first.session.scope, seed: seed, keys: ["1": transport])
        let partial = try await first.inboxSnapshot()
        XCTAssertEqual(partial.states[1], .missingDependencies)
        XCTAssertEqual(partial.states[2], .missingKey)
        XCTAssertEqual(partial.states[3], .applied)
        XCTAssertEqual(partial.applied, 0)
        XCTAssertThrowsError(try partial.restoredBook())
        await first.lock()
        let next = try open(generation: 2)
        let d = try delivery("4", version: "1", raw: main)
        try await next.receivePage(scope: next.session.scope, after: "3", data: page([d], next: 4, high: 4))
        try await next.recoverPostings(scope: next.session.scope, seed: seed, keys: ["1": transport, "2": transport])
        let complete = try await open(generation: 3).inboxSnapshot()
        XCTAssertEqual(complete.applied, 4)
        let book = try complete.restoredBook()
        XCTAssertEqual(book.history.count, 3)
        XCTAssertEqual(try book.summary().expense, 300)
        XCTAssertTrue(book.pendingSeal.isEmpty)
        let bad = try delivery("5", version: "3", raw: main)
        let unknown = try delivery("6", version: "1", raw: Data("{}".utf8))
        try await next.receivePage(scope: next.session.scope, after: "4", data: page([bad,unknown], next: 6, high: 6))
        try await next.recoverPostings(scope: next.session.scope, seed: seed,
                                       keys: ["1": transport, "3": SymmetricKey(size: .bits256)])
        let gap = try await next.inboxSnapshot()
        XCTAssertEqual(gap.applied, 4)
        XCTAssertEqual(gap.states[5], .quarantined)
        XCTAssertEqual(gap.states[6], .requiresUpgrade)
        XCTAssertThrowsError(try gap.restoredBook())
    }

    func testStrongAliasesBothDirections() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "operation-digests-v1", withExtension: "json"))
        let vectors = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: [String: Any]])
        let original = try XCTUnwrap(vectors["original"]?["input"] as? [String: Any])
        let empty = Journal(currency: .CNY, timezone: "Asia/Shanghai",
                            accounts: ["bank": .asset, "food": .expense], liquid: ["bank"])
        var obj = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(empty)) as? [String: Any])
        obj["bookID"] = original["book_id"]
        let seed = try JSONDecoder().decode(Journal.self, from: JSONSerialization.data(withJSONObject: obj))
        func seal(_ name: String, _ cursor: String) throws -> FinanceInbox.Delivery {
            let bytes = try JSONSerialization.data(withJSONObject: XCTUnwrap(vectors[name]?["input"]))
            let record = try FinanceRecord.seal(bytes, owner: "42", epoch: "1", version: "2", key: transport)
            return .init(cursor: cursor, deviceId: device, recordId: record.recordId, envelope: record.envelope)
        }
        let keys = ["2": transport]
        for order in [["original","new_op","other_entity"], ["other_entity","new_op","original"]] {
            var stream = FinanceInbox(owner: "42", epoch: "1")
            try stream.accept(after: "0", data: page([seal(order[0], "1")], next: 1, high: 3))
            try stream.restore(seed, keys: keys)
            XCTAssertThrowsError(try stream.restoredBook())
            try stream.accept(after: "1", data: page([seal(order[1], "2"), seal(order[2], "3")], next: 3, high: 3))
            try stream.restore(seed, keys: [:])
            XCTAssertThrowsError(try stream.restoredBook())
            try stream.restore(seed, keys: keys)
            let restored = try stream.restoredBook()
            XCTAssertEqual(try restored.summary().expense, 3800)
            XCTAssertEqual(restored.ledger.transactions.count, 1)
            XCTAssertEqual(restored.ledger.transactions.first?.id, original["entity_id"] as? String)
            XCTAssertEqual(stream.restoredAliases.count, 2)
            try stream.accept(after: "3", data: page([seal("changed_date", "4")], next: 4, high: 4))
            try stream.restore(seed, keys: keys)
            XCTAssertThrowsError(try stream.restoredBook())
        }
    }

    func testSixPlatformPostingPages() async throws {
        defer { try? FileManager.default.removeItem(at: url) }
        func json(_ name: String) throws -> Any {
            let file = try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: "json"))
            return try JSONSerialization.jsonObject(with: Data(contentsOf: file))
        }
        let vectors = try XCTUnwrap(json("operation-digests-v1") as? [String: [String: Any]])
        let original = try XCTUnwrap(vectors["original"]?["input"] as? [String: Any])
        let empty = Journal(currency: .CNY, timezone: "Asia/Shanghai",
                            accounts: ["bank": .asset, "food": .expense], liquid: ["bank"])
        var obj = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(empty)) as? [String: Any])
        obj["bookID"] = original["book_id"]
        let seed = try JSONDecoder().decode(Journal.self, from: JSONSerialization.data(withJSONObject: obj))
        let pages = try XCTUnwrap(json("posting-pages-v1") as? [[String: Any]])
        XCTAssertEqual(pages.count, 3)
        let keys = ["2": SymmetricKey(data: Data(0..<32))]
        for (index, page) in pages.enumerated() {
            let receiver = try open(generation: UInt64(index + 1))
            try await receiver.receivePage(scope: receiver.session.scope, after: String(index * 2),
                                           data: JSONSerialization.data(withJSONObject: page))
            try await receiver.recoverPostings(scope: receiver.session.scope, seed: seed, keys: keys)
            let stream = try await receiver.inboxSnapshot()
            XCTAssertEqual(stream.received, Int64((index + 1) * 2))
            XCTAssertEqual(stream.highWater, 6)
            if index < 2 { XCTAssertThrowsError(try stream.restoredBook()) }
            await receiver.lock()
        }
        let restored = try await open(generation: 4).inboxSnapshot()
        XCTAssertEqual(restored.applied, 6)
        XCTAssertEqual(restored.items.count, 6)
        let book = try restored.restoredBook()
        XCTAssertEqual(book.ledger.transactions.count, 1)
        XCTAssertEqual(try book.summary().expense, 3800)
        XCTAssertEqual(try book.summary().balances["bank"], -3800)
    }

    func testDurablePage() async throws {
        defer { try? FileManager.default.removeItem(at: url) }
        let service = try open()
        let scope = service.session.scope
        let a = try row(1), b = try row(2), c = try row(3)
        let first = try page([a], next: 1, high: 3)
        try await service.receivePage(scope: scope, after: "0", data: first)
        let sealed = try Data(contentsOf: url)
        XCTAssertNil(sealed.range(of: Data(a.recordId.utf8)))
        XCTAssertNil(sealed.range(of: Data(a.envelope.ciphertext.utf8)))
        for bad in [try page([a, c], next: 3, high: 3), try page([b, a], next: 2, high: 3),
                    try page([row(1)], next: 1, high: 3), try page([a, b], next: 2, high: 4),
                    try page([a, b], next: 3, high: 3)] {
            do { try await service.receivePage(scope: scope, after: "0", data: bad); XCTFail() } catch {}
            XCTAssertEqual(try Data(contentsOf: url), sealed)
        }
        service.session.revoke()
        do { try await service.receivePage(scope: scope, after: "0", data: first); XCTFail() } catch FinanceError.locked {}
        let reopened = try open(generation: 2)
        do { try await reopened.receivePage(scope: scope, after: "0", data: first); XCTFail() } catch FinanceError.denied {}
        let live = reopened.session.scope
        try await reopened.receivePage(scope: live, after: "0", data: first)
        let resumed = try await reopened.inboxSnapshot()
        XCTAssertEqual(resumed.received, 1)
        XCTAssertEqual(resumed.highWater, 3)
        try await reopened.receivePage(scope: live, after: "1", data: page([b, c], next: 3, high: 3))
        let complete = try await reopened.inboxSnapshot()
        XCTAssertEqual(complete.received, 3)
        XCTAssertEqual(complete.applied, 0)
        for other in [try open(owner: "43"), try open(epoch: "2")] {
            do { _ = try await other.inboxSnapshot(); XCTFail() } catch {}
        }
        var corrupt = try Data(contentsOf: url)
        corrupt[0] ^= 1
        try corrupt.write(to: url)
        do { _ = try await reopened.inboxSnapshot(); XCTFail() } catch {}
        XCTAssertEqual(try Data(contentsOf: url), corrupt)
    }
}
#endif
