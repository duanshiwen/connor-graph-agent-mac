#if FINANCE_ISOLATED_TESTS
import XCTest
import CryptoKit
@testable import FinanceCore

final class ClaimApprovalTests: XCTestCase, @unchecked Sendable {
    func testApprovedClaimsReopenAndRecheck() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(financeID())
        defer { try? FileManager.default.removeItem(at: file) }
        let key = SymmetricKey(size: .bits256)
        let scope = FinanceSession.Scope(owner: "42", device: "d", session: "s", epoch: "1", generation: 1)
        func open(_ j: Journal) throws -> FinanceService {
            let session = try FinanceSession(scope: scope, foreground: true, unlocked: true, writable: true)
            return FinanceService(isolated: j, file: file, session: session, testKey: key)
        }
        let binding = try FinanceSession(scope: scope, foreground: true, unlocked: true, writable: true).storageBinding
        func reopen() throws -> Journal {
            let sealed = try AES.GCM.SealedBox(combined: Data(contentsOf: file))
            let bytes = try AES.GCM.open(sealed, using: key, authenticating: binding)
            return try JSONDecoder().decode(Journal.self, from: bytes)
        }
        let source = try ClaimSample.load()
        let sample = try source.journal(3)
        let first = try open(sample)
        var claims = source.plan(3)
        claims[0].due = "2025-02-29"
        XCTAssertThrowsError(try sample.claimRevision(claims))
        claims[0].due = "2024-03-31"
        claims[0].status = .submitted
        let cancelled = try await first.prepareClaims(claims)
        await first.cancel()
        do { _ = try await first.confirmFromNativeView(cancelled); XCTFail() } catch FinanceError.stale {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        let preview = try await first.prepareClaims(claims)
        let op = try await first.confirmFromNativeView(preview)
        let retry = try await first.confirmFromNativeView(preview)
        XCTAssertEqual(op, retry)
        await first.lock()
        let saved = try reopen()
        XCTAssertEqual(saved.history.count, 2)
        let replay = try saved.verifiedReplay()
        XCTAssertEqual(replay.history[preview.command.requestID]?.command.claims?.claims[0].status, .submitted)
        XCTAssertEqual(try replay.currentClaims().balances["trip"]?.progress, "已结清")
        XCTAssertEqual(try replay.currentClaims().balances["other"]?.progress, "已转自费")
        XCTAssertEqual(try saved.currentClaims().balances["trip"]?.outstanding, 0)
        XCTAssertEqual(try saved.currentClaims().balances["trip"]?.missingDocuments, ["d1","d2"])
        let service = try open(saved)
        func reverse(_ id: String) async throws {
            let undo = Mutation(requestID: financeID(), bookID: saved.bookID, currency: .CNY,
                                changes: [Revision(txID: id, parent: saved.heads[id], replacement: nil)])
            let draft = try await service.prepare(undo)
            _ = try await service.confirmFromNativeView(draft)
        }
        try await reverse("r2")
        let partial = try reopen().currentClaims(available: ["d1","d2"])
        XCTAssertEqual(partial.balances["trip"]?.outstanding, 30000)
        XCTAssertEqual(partial.staleTransactions, ["r2"])
        XCTAssertEqual(partial.balances["trip"]?.progress, "部分到账")
        XCTAssertTrue(try XCTUnwrap(partial.balances["trip"]).completeDocuments)
        do { _ = try await service.prepareClaims(claims); XCTFail() } catch FinanceError.invalid {}
        try await reverse("a")
        let stale = try reopen().currentClaims()
        XCTAssertNil(stale.balances["trip"])
        XCTAssertEqual(stale.staleTransactions, ["r2", "a"])
        XCTAssertEqual(stale.balances["other"]?.personal, 30000)
        XCTAssertEqual(try reopen().summary().expense, 30000)
    }
}
#endif
