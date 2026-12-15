#if FINANCE_ISOLATED_TESTS
import XCTest
import CryptoKit
@testable import FinanceCore

final class MonthCycleTests: XCTestCase, @unchecked Sendable {
    private struct Fixture: Decodable {
        let currency: Currency
        let accounts: [String: AccountKind]
        let liquid: Set<String>
        let from_day, until: String
        let transactions: [Posting]
        let correction: Posting
        let checkpoints: [[String: String]]
    }

    private func check(_ statement: Statement, _ checkpoint: [String: String]) throws {
        var actual = ["income": String(statement.income), "expense": String(statement.expense),
                      "net": String(try XCTUnwrap(statement.netAssets))]
        for account in ["bank", "cash", "card", "receivable", "broker"] {
            actual[account] = String(try XCTUnwrap(statement.balances[account]))
        }
        XCTAssertEqual(actual, checkpoint)
    }

    func testMonthCycleAcrossEncryptedReopenAndReadOnlyRecovery() async throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "month-cycle-v1", withExtension: "json"))
        let f = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: url))
        guard f.transactions.count == 11, f.checkpoints.count == 12 else { return XCTFail() }
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent(financeID(), isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: folder) }
        let file = folder.appendingPathComponent("journal")
        let key = SymmetricKey(size: .bits256)
        func session(_ generation: UInt64) throws -> FinanceSession {
            let scope = FinanceSession.Scope(owner: "42", device: "d", session: financeID(), epoch: "1", generation: generation)
            return try FinanceSession(scope: scope, foreground: true, unlocked: true, writable: true)
        }
        let book = Journal(currency: f.currency, timezone: "Asia/Shanghai", accounts: f.accounts, liquid: f.liquid)
        let first = try FinanceService(isolated: book, file: file, session: session(1), testKey: key)
        var heads = [String: String]()
        for (i, tx) in f.transactions.enumerated() {
            let mutation = Mutation(requestID: financeID(), bookID: book.bookID, currency: f.currency,
                                    changes: [Revision(txID: tx.id, parent: nil, replacement: tx)])
            if i == 0 {
                let cancelled = try await first.prepare(mutation)
                await first.cancel()
                do { _ = try await first.confirmFromNativeView(cancelled); XCTFail() } catch FinanceError.stale {}
                XCTAssertFalse(fm.fileExists(atPath: file.path))
            }
            let draft = try await first.prepare(mutation)
            try check(draft.after, f.checkpoints[i])
            let operation = try await first.confirmFromNativeView(draft)
            heads[tx.id] = operation
            if i == 0 {
                let repeated = try await first.confirmFromNativeView(draft)
                XCTAssertEqual(repeated, operation)
            }
            let current = try await first.snapshot()
            XCTAssertEqual(current.history.count, i + 1)
            try check(current.summary(), f.checkpoints[i])
        }
        var inputs = MonthReport.Inputs(month: String(f.from_day.prefix(7)), display: f.currency)
        let report = try await first.prepareMonthReport(inputs)
        let old = try XCTUnwrap(report.command.report)
        XCTAssertEqual(old.from, f.from_day)
        XCTAssertEqual(old.until, f.until)
        _ = try await first.confirmFromNativeView(report)
        await first.lock()

        let fresh = try session(2)
        let box = try AES.GCM.SealedBox(combined: Data(contentsOf: file))
        let clear = try AES.GCM.open(box, using: key, authenticating: fresh.storageBinding)
        let opened = try JSONDecoder().decode(Journal.self, from: clear).verifiedReplay()
        XCTAssertEqual(opened.reports, [old])
        let second = FinanceService(isolated: opened, file: file, session: fresh, testKey: key)
        let row = try XCTUnwrap(PostingSearch().results(in: opened).first { $0.id == f.correction.id })
        var edit = try Booking.edit(row, in: opened)
        edit.amount = f.currency.display(4000)
        let correction = try edit.command(in: opened)
        XCTAssertEqual(correction.changes.first?.parent, heads[f.transactions[2].id])
        XCTAssertEqual(correction.changes.first?.replacement, f.correction)
        let preview = try await second.prepare(correction)
        _ = try await second.confirmFromNativeView(preview)
        inputs.previous = old.id
        let revised = try await second.prepareMonthReport(inputs)
        let new = try XCTUnwrap(revised.command.report)
        _ = try await second.confirmFromNativeView(revised)
        let saved = try await second.snapshot()
        XCTAssertEqual(saved.history[old.id]?.command.report, old)
        XCTAssertEqual(saved.history[new.id]?.command.report, new)
        XCTAssertEqual(old.statement.expense, 13200)
        XCTAssertEqual(new.statement.expense, 13400)
        XCTAssertEqual(new.statement.expense - old.statement.expense, 200)
        XCTAssertEqual(try XCTUnwrap(new.statement.netAssets) - XCTUnwrap(old.statement.netAssets), -200)
        XCTAssertEqual(try new.changes(since: old), [f.correction.id])
        XCTAssertTrue(saved.ledger.transactions.contains(f.transactions[3]))
        try check(saved.summary(), f.checkpoints[11])
        try check(new.statement, f.checkpoints[11])

        let draft = try await second.beginLocalBackup()
        let archive = try await second.confirmLocalBackup(id: draft.id, reentered: draft.material)
        do {
            _ = try await second.prepareReadOnlyRestore(archive, material: BackupContainer.newRecoveryMaterial())
            XCTFail()
        } catch CryptoKitError.authenticationFailure {}
        let restore = try await second.prepareReadOnlyRestore(archive, material: draft.material)
        XCTAssertTrue(restore.preview.missingSourceKey)
        XCTAssertEqual(restore.preview.postingCount, 11)
        XCTAssertEqual(restore.preview.operationCount, 14)
        let activeBytes = try Data(contentsOf: file)
        try await second.confirmReadOnlyRestore(id: restore.id)
        let copy = try await second.openReadOnlyCopy(id: restore.id, material: draft.material)
        XCTAssertEqual(copy.summary, restore.preview)
        try check(copy.statement, f.checkpoints[11])
        XCTAssertEqual(try Data(contentsOf: file), activeBytes)
    }
}
#endif
