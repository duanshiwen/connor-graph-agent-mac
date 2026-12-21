#if FINANCE_ISOLATED_TESTS
import XCTest
import CryptoKit
@testable import FinanceCore

final class JournalProjectionTests: XCTestCase, @unchecked Sendable {
    private let key = SymmetricKey(size: .bits256)
    private let empty = Journal(currency: .CNY, timezone: "Asia/Shanghai", accounts: ["bank": .asset, "food": .expense], liquid: ["bank"])

    private func command() throws -> Mutation {
        let note = #"{"history":{"time":"11111111-1111-4111-8111-111111111111"}} / time"# + " · 合成"
        let tx = try Posting(id: financeID(), business_date: "2024-03-01",
                             entries: [Entry("food", 10), Entry("bank", -10)], note: note)
        return Mutation(requestID: "synthetic/time", bookID: empty.bookID, currency: .CNY,
                        changes: [Revision(txID: tx.id, parent: nil, replacement: tx)])
    }

    func testAuthenticatedProjectionRejectsOtherInputsAndPreservesDates() throws {
        let mutation = try command()
        var projected = empty
        let other = try Booking(account: "bank", counterparty: "food", amount: "2", date: "2024-02-29").command(in: empty)
        _ = try projected.apply(other, sync: false)
        _ = try projected.apply(mutation, sync: false)
        let aad = Data("bound".utf8), binding = Data("store".utf8)
        XCTAssertThrowsError(try Journal.Projection(projected, request: mutation.requestID, revision: 0, key: key, digest: aad))
        let candidate = try Journal.Projection(projected, request: mutation.requestID, revision: 1, key: key, digest: aad)
        let time = Date(timeIntervalSinceReferenceDate: 800000000.125)
        XCTAssertThrowsError(try candidate.finalize(other, at: time, key: key, digest: aad, binding: binding))
        XCTAssertThrowsError(try candidate.finalize(mutation, at: time, key: key, digest: Data(), binding: binding))
        XCTAssertThrowsError(try candidate.finalize(mutation, at: time, key: SymmetricKey(size: .bits256), digest: aad, binding: binding))
        let result = try candidate.finalize(mutation, at: time, key: key, digest: aad, binding: binding)
        let box = try AES.GCM.SealedBox(combined: result.bytes)
        let bytes = try AES.GCM.open(box, using: key, authenticating: binding)
        let saved = try JSONDecoder().decode(Journal.self, from: bytes).verifiedReplay()
        XCTAssertEqual(saved.ledger, projected.ledger)
        XCTAssertEqual(saved.history[other.requestID]?.time, projected.history[other.requestID]?.time)
        XCTAssertEqual(saved.history[mutation.requestID]?.time, time)
        XCTAssertEqual(saved.history.mapValues(\.time), result.journal.history.mapValues(\.time))
        XCTAssertEqual(saved.history[mutation.requestID]?.command, mutation)
    }

    func testWarmSummaryRequiresCurrentFileAndAuthorization() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(financeID())
        defer { try? FileManager.default.removeItem(at: file) }
        let scope = FinanceSession.Scope(owner: "42", device: "d", session: "s", epoch: "1", generation: 1)
        let session = try FinanceSession(scope: scope, foreground: true, unlocked: true, writable: true)
        let service = FinanceService(isolated: empty, file: file, session: session, testKey: key)
        let initial = try await service.report()
        let draft = try await service.prepare(command())
        let uncommitted = try await service.report()
        XCTAssertEqual(initial, uncommitted)
        _ = try await service.confirmFromNativeView(draft)
        let warm = try await service.report()
        XCTAssertEqual(warm, draft.after)
        XCTAssertEqual(warm.expense, 10)
        try Data(contentsOf: file).write(to: file, options: .atomic)
        do { _ = try await service.report(); XCTFail() } catch FinanceError.stale {}
        session.revoke()
        do { _ = try await service.report(); XCTFail() } catch {}
    }

    func testForgedPreviewAndFailedWriteLeaveReceiptRetryable() async throws {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent(financeID(), isDirectory: true)
        let file = folder.appendingPathComponent("sealed")
        let scope = FinanceSession.Scope(owner: "42", device: "d", session: "s", epoch: "1", generation: 1)
        let session = try FinanceSession(scope: scope, foreground: true, unlocked: true, writable: true)
        let service = FinanceService(isolated: empty, file: file, session: session, testKey: key)
        let mutation = try command()
        let preview = try await service.prepare(mutation)
        let fake = FinanceService.Preview(id: preview.id, digest: preview.digest, command: preview.command,
                                          before: preview.before, after: preview.before, expires: preview.expires)
        do { _ = try await service.confirmFromNativeView(fake); XCTFail() } catch FinanceError.stale {}
        do { _ = try await service.confirmFromNativeView(preview); XCTFail() } catch is CocoaError {}
        let pending = try await service.receipt(for: mutation)
        XCTAssertNil(pending)
        let state = try await service.snapshot()
        XCTAssertTrue(state.history.isEmpty)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: folder) }
        let start = Date()
        let id = try await service.confirmFromNativeView(preview)
        let bytes = try Data(contentsOf: file)
        let again = try await service.confirmFromNativeView(preview)
        XCTAssertEqual(id, again)
        XCTAssertEqual(try Data(contentsOf: file), bytes)
        let box = try AES.GCM.SealedBox(combined: bytes)
        let raw = try AES.GCM.open(box, using: key, authenticating: session.storageBinding)
        let saved = try JSONDecoder().decode(Journal.self, from: raw).verifiedReplay()
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(saved.history[mutation.requestID]?.time), start)
        XCTAssertEqual(saved.history.count, 1)
        XCTAssertEqual(try saved.summary(), preview.after)
    }
}
#endif
