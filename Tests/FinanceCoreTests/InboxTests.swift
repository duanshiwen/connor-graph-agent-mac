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
