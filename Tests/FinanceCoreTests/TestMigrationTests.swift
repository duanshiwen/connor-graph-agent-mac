#if FINANCE_ISOLATED_TESTS
import XCTest
import CryptoKit
@testable import FinanceCore

final class TestMigrationTests: XCTestCase, @unchecked Sendable {
    private struct Fixture: Decodable {
        let accounts: [String: AccountKind]
        let liquid: Set<String>
        let transactions: [Posting]
    }

    private final class Clock: @unchecked Sendable {
        private let mutex = NSLock()
        private var instant = ContinuousClock.now
        func now() -> ContinuousClock.Instant { mutex.withLock { instant } }
        func expire() { mutex.withLock { instant = instant.advanced(by: .seconds(300)) } }
    }

    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent(financeID(), isDirectory: true)
    private var file: URL { folder.appendingPathComponent("source") }
    private let sourceKey = SymmetricKey(size: .bits256)
    private let clock = Clock()

    private func session(_ owner: String = "42", epoch: String = "1") throws -> FinanceSession {
        let scope = FinanceSession.Scope(owner: owner, device: financeID(), session: financeID(), epoch: epoch, generation: 1)
        return try FinanceSession(scope: scope, foreground: true, unlocked: true, writable: true)
    }

    private func source() async throws -> FinanceService {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "month-cycle-v1", withExtension: "json"))
        let f = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: url))
        let journal = Journal(currency: .CNY, timezone: "Asia/Shanghai", accounts: f.accounts, liquid: f.liquid)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let service = try FinanceService(isolated: journal, file: file, session: session(), testKey: sourceKey)
        for tx in f.transactions.prefix(7) {
            let command = Mutation(requestID: financeID(), bookID: journal.bookID, currency: .CNY,
                                   changes: [Revision(txID: tx.id, parent: nil, replacement: tx)])
            let preview = try await service.prepare(command)
            _ = try await service.confirmFromNativeView(preview)
        }
        return service
    }

    func testPublishOnceReopenAndIndependentWrites() async throws {
        let service = try await source()
        defer { try? FileManager.default.removeItem(at: folder) }
        let original = try await service.snapshot()
        let before = try Data(contentsOf: file)
        let grant = try await service.authorizeSummaryFromNativeView(scope: service.session.scope, book: original.bookID)
        let output = try await service.exportTestMigration(syncEnabled: false)
        let target = try TestMigration(session: session(), book: original.bookID, targetKey: SymmetricKey(size: .bits256), syncEnabled: false)
        let ticket = try await target.preview(output.archive, material: output.material)
        XCTAssertEqual(ticket.summary, output.summary)
        XCTAssertEqual(ticket.summary.revision, 7)
        XCTAssertEqual(ticket.summary.postings, 7)
        XCTAssertEqual(ticket.summary.statement.expense, 13200)
        XCTAssertEqual(ticket.summary.statement.netAssets, 886800)
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.directory.path))
        try await target.confirmFromNativeView(ticket)
        defer { try? FileManager.default.removeItem(at: target.directory) }
        do { try await target.confirmFromNativeView(ticket); XCTFail() } catch FinanceError.stale {}
        let copy = try await target.reopen()
        let status = await copy.requestSummary(scope: copy.session.scope, book: original.bookID, grant: grant)
        XCTAssertEqual(status.status, .SCOPE_DENIED)
        let restored = try await copy.snapshot()
        XCTAssertEqual(restored.heads, original.heads)
        XCTAssertEqual(restored.ledger, original.ledger)
        XCTAssertEqual(restored.history.mapValues(\.command), original.history.mapValues(\.command))
        let box = try AES.GCM.SealedBox(combined: Data(contentsOf: target.directory.appendingPathComponent("journal")))
        XCTAssertThrowsError(try AES.GCM.open(box, using: sourceKey, authenticating: copy.session.storageBinding))
        let form = Booking(account: "bank", counterparty: "food", amount: "1", date: "2026-12-20")
        let changed = try await copy.prepare(form.command(in: restored))
        _ = try await copy.confirmFromNativeView(changed)
        let current = try await target.reopen().report()
        XCTAssertEqual(current.expense, 13300)
        let unchanged = try await service.report()
        XCTAssertEqual(unchanged.expense, 13200)
        XCTAssertEqual(try Data(contentsOf: file), before)
    }

    func testWrongScopeMaterialTamperAndPartialRejected() async throws {
        let service = try await source()
        defer { try? FileManager.default.removeItem(at: folder) }
        let book = try await service.snapshot().bookID
        let output = try await service.exportTestMigration(syncEnabled: false)
        let backup = try await service.beginLocalBackup()
        let partial = try await service.confirmLocalBackup(id: backup.id, reentered: backup.material)
        let key = SymmetricKey(size: .bits256)
        for (identity, id, local) in try [(session("43"), book, key), (session(epoch: "2"), book, key),
                                          (session(), financeID(), key), (session(), book, sourceKey)] {
            let target = try TestMigration(session: identity, book: id, targetKey: local, syncEnabled: false)
            do { _ = try await target.preview(output.archive, material: output.material); XCTFail() } catch FinanceError.denied {}
            XCTAssertFalse(FileManager.default.fileExists(atPath: target.directory.path))
        }
        let target = try TestMigration(session: session(), book: book, targetKey: key, syncEnabled: false)
        var corrupt = output.archive
        corrupt[corrupt.count - 1] ^= 1
        for (archive, material) in [(output.archive, BackupContainer.newRecoveryMaterial()), (corrupt, output.material),
                                    (partial, backup.material)] {
            do { _ = try await target.preview(archive, material: material); XCTFail() } catch {}
        }
        let readOnly = try await service.previewLocalBackup(partial, material: backup.material)
        XCTAssertEqual(readOnly.postingCount, 7)
        do { _ = try await service.previewLocalBackup(output.archive, material: output.material); XCTFail() } catch {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.directory.path))
    }

    func testExpiryRevocationPublicationRaceAndFailure() async throws {
        let source = try await source()
        let fm = FileManager.default
        defer { try? fm.removeItem(at: folder) }
        let book = try await source.snapshot().bookID
        let output = try await source.exportTestMigration(syncEnabled: false)
        let identity = try session()
        let target = try TestMigration(session: identity, book: book, targetKey: SymmetricKey(size: .bits256),
                                       syncEnabled: false, now: { self.clock.now() })
        let expired = try await target.preview(output.archive, material: output.material)
        clock.expire()
        do { try await target.confirmFromNativeView(expired); XCTFail() } catch FinanceError.stale {}
        let cancelled = try await target.preview(output.archive, material: output.material)
        await target.cancel()
        do { try await target.confirmFromNativeView(cancelled); XCTFail() } catch FinanceError.stale {}
        let failed = try await target.preview(output.archive, material: output.material)
        do { try await target.confirmFromNativeView(failed) { throw FinanceError.overflow }; XCTFail() } catch FinanceError.overflow {}
        XCTAssertFalse(fm.fileExists(atPath: target.directory.path))
        let conflict = try await target.preview(output.archive, material: output.material)
        let sentinel = Data("synthetic-existing".utf8)
        do {
            try await target.confirmFromNativeView(conflict) {
                try sentinel.write(to: target.directory, options: .withoutOverwriting)
            }
            XCTFail()
        } catch FinanceError.stale {}
        XCTAssertEqual(try Data(contentsOf: target.directory), sentinel)
        try fm.removeItem(at: target.directory)
        let revoked = try await target.preview(output.archive, material: output.material)
        do { try await target.confirmFromNativeView(revoked) { identity.revoke() }; XCTFail() } catch FinanceError.locked {}
        XCTAssertFalse(fm.fileExists(atPath: target.directory.path))
    }

    func testRefusePendingSyncAndOriginals() async throws {
        let service = try await source()
        defer { try? FileManager.default.removeItem(at: folder) }
        var book = try await service.snapshot()
        do { _ = try await service.exportTestMigration(syncEnabled: true); XCTFail() } catch FinanceError.denied {}
        let form = Booking(account: "bank", counterparty: "food", amount: "1", date: "2026-12-20")
        _ = try book.apply(form.command(in: book), sync: true)
        let queued = try FinanceService(isolated: book, file: file, session: session(), testKey: sourceKey)
        do { _ = try await queued.exportTestMigration(syncEnabled: false); XCTFail() } catch FinanceError.denied {}
        let draft = try await service.prepareOriginal(Data("synthetic".utf8))
        try await service.confirmOriginal(draft.id)
        do { _ = try await service.exportTestMigration(syncEnabled: false); XCTFail() } catch FinanceError.denied {}
    }
}
#endif
