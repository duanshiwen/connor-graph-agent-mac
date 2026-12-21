#if FINANCE_ISOLATED_TESTS
import XCTest
import CryptoKit
@testable import FinanceCore

final class ClaimApprovalTests: XCTestCase, @unchecked Sendable {
    func testMissingOriginalInvalidatesApproval() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(financeID())
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let source = try ClaimSample.load()
        let scope = FinanceSession.Scope(owner: "42", device: "d", session: "s", epoch: "1", generation: 1)
        let session = try FinanceSession(scope: scope, foreground: true, unlocked: true, writable: true)
        let service = FinanceService(isolated: try source.journal(3), file: root.appendingPathComponent("ledger"),
                                     session: session, testKey: SymmetricKey(size: .bits256))
        let doc = try await service.prepareOriginal(Data("synthetic voucher".utf8))
        try await service.confirmOriginal(doc.id)
        var claims = source.plan(3)
        claims[0].documents = [doc.id]
        let draft = try await service.prepareClaims(claims)
        XCTAssertNotNil(draft.claimDocuments[doc.id])
        let vault = try XCTUnwrap(fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            .first { $0.lastPathComponent.hasPrefix("originals-") })
        try fm.moveItem(at: vault, to: root.appendingPathComponent("offline"))
        do { _ = try await service.confirmFromNativeView(draft); XCTFail() } catch FinanceError.stale {}
        let after = try await service.snapshot()
        XCTAssertNil(after.claimHead)
    }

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
        let recovery = try BackupSummary(journal: reopen().verifiedReplay(), sourceAvailable: false, epoch: "1", olderEpoch: false)
        XCTAssertTrue(recovery.reviewClaims)
        XCTAssertTrue(recovery.outstanding.isEmpty)
        XCTAssertEqual(recovery.timeline.last?.reversals, 1)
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
