#if FINANCE_ISOLATED_TESTS
import XCTest
@testable import FinanceCore

final class SyncCenterTests: XCTestCase, @unchecked Sendable {
    private func page() throws -> Data {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "posting-pages-v1", withExtension: "json"))
        let records = try JSONDecoder().decode([FinanceInbox.Page].self, from: Data(contentsOf: url)).flatMap(\.records)
        XCTAssertEqual(records.count, 6)
        return try JSONEncoder().encode(FinanceInbox.Page(records: Array(records.prefix(5)), nextCursor: "5", highWater: "6", hasMore: true))
    }

    func testProtectedProgressSnapshots() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(financeID())
        let url = file.appendingPathExtension("inbox")
        defer { try? FileManager.default.removeItem(at: url) }
        let scope = FinanceSession.Scope(owner: "42", device: financeID(), session: "s", epoch: "1", generation: 1)
        let session = try FinanceSession(scope: scope, foreground: true, unlocked: true, writable: true)
        var journal = Journal(currency: .CNY, timezone: "Asia/Shanghai", accounts: ["bank": .asset, "food": .expense], liquid: ["bank"])
        let form = Booking(account: "bank", counterparty: "food", amount: "1", date: "2024-02-01")
        _ = try journal.apply(form.command(in: journal), sync: true)
        let service = FinanceService(isolated: journal, file: file, session: session)
        let local = try await service.syncProgress(scope: scope, book: journal.bookID)
        XCTAssertEqual(local.pendingSeal, 1)
        XCTAssertNil(local.account)
        XCTAssertNil(local.awaitingReceipt)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        try await service.receivePage(scope: scope, after: "0", data: page())
        let states: [FinanceInbox.State] = [.applied, .missingKey, .conflict, .missingDependencies]
        for (index, state) in states.enumerated() {
            try await service.markSyntheticInbox(Int64(index + 1), as: state)
        }
        let before = try Data(contentsOf: url)
        let snapshot = try await service.syncProgress(scope: scope, book: journal.bookID)
        let first = try XCTUnwrap(snapshot.account)
        XCTAssertEqual(first.received, 5)
        XCTAssertEqual(first.highWater, 6)
        XCTAssertEqual(first.missing, 1)
        XCTAssertEqual(first.processed, 1)
        for state in states + [.received] { XCTAssertEqual(first.counts[state], 1) }
        XCTAssertEqual(before, try Data(contentsOf: url))
        try await service.markSyntheticInbox(2, as: .applied)
        let updated = try await service.syncProgress(scope: scope, book: journal.bookID)
        XCTAssertEqual(updated.account?.processed, 3)
        XCTAssertEqual(updated.account?.counts[.applied], 2)
        XCTAssertEqual(updated.account?.counts[.conflict], 1)
        try await service.markSyntheticInbox(4, as: .stagedBlock)
        let staged = try await service.syncProgress(scope: scope, book: journal.bookID)
        XCTAssertEqual(staged.account?.processed, 4)
        XCTAssertEqual(staged.account?.counts[.applied], 2)
        let other = FinanceSession.Scope(owner: "43", device: scope.device, session: "s", epoch: "1", generation: 1)
        do { _ = try await service.syncProgress(scope: other, book: journal.bookID); XCTFail() } catch FinanceError.denied {}
        do { _ = try await service.syncProgress(scope: scope, book: financeID()); XCTFail() } catch FinanceError.denied {}
        session.revoke()
        do { _ = try await service.syncProgress(scope: scope, book: journal.bookID); XCTFail() } catch FinanceError.locked {}
    }

    func testInconsistentDetailsAndContiguousCheckpointFailClosed() throws {
        var inbox = FinanceInbox(owner: "42", epoch: "1")
        try inbox.accept(after: "0", data: page())
        try inbox.mark(1, as: .applied)
        let raw = try JSONEncoder().encode(inbox)
        for key in ["states", "items", "indices", "applied", "highWater"] {
            var bad = try XCTUnwrap(JSONSerialization.jsonObject(with: raw) as? [String: Any])
            if key == "applied" || key == "highWater" { bad[key] = 0 } else { bad[key] = [String: Any]() }
            XCTAssertThrowsError(try JSONDecoder().decode(FinanceInbox.self, from: JSONSerialization.data(withJSONObject: bad))
                .progress(owner: "42", epoch: "1"))
        }
        XCTAssertThrowsError(try inbox.progress(owner: "42", epoch: "2"))
    }
}
#endif
