#if FINANCE_ISOLATED_TESTS && FINANCE_PERFORMANCE && !DEBUG
import XCTest
import CryptoKit
@testable import FinanceCore

// CONNOR_FINANCE_PERFORMANCE=1 bash Scripts/verify-finance-core.sh
// Measures the shared Swift core on the build host. No UI, network, or Keychain.
final class FinancePerformanceTests: XCTestCase, @unchecked Sendable {
    private func changes(_ count: Int, book: String) throws -> Mutation {
        let entries = try [Entry("food", 1), Entry("bank", -1)]
        let changes = (0..<count).map { _ in
            let tx = Posting(id: financeID(), business_date: "2024-02-29", entries: entries)
            return Revision(txID: tx.id, parent: nil, replacement: tx)
        }
        return Mutation(requestID: financeID(), bookID: book, currency: .CNY, changes: changes)
    }

    private func distribution(_ name: String, _ samples: [UInt64]) {
        XCTAssertEqual(samples.count, 20)
        let sorted = samples.sorted().map { Double($0) / 1_000_000 }
        // Nearest rank ceil(0.95 * 20) = 19.
        print("\(name) p95_ms=\(sorted[18]) sorted_ms=\(sorted)")
    }

    func testEncryptedLocalJournal() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(financeID())
        defer { try? FileManager.default.removeItem(at: file) }
        let journal = Journal(currency: .CNY, timezone: "Asia/Shanghai", accounts: ["bank": .asset, "food": .expense], liquid: ["bank"])
        let scope = FinanceSession.Scope(owner: "42", device: "d", session: "s", epoch: "1", generation: 1)
        let session = try FinanceSession(scope: scope, foreground: true, unlocked: true, writable: true)
        let key = SymmetricKey(size: .bits256)
        let service = FinanceService(isolated: journal, file: file, session: session, testKey: key)
        for _ in 0..<10 {
            let draft = try await service.prepare(changes(10_000, book: journal.bookID))
            _ = try await service.confirmFromNativeView(draft)
        }
        let warm = try await service.report()
        XCTAssertEqual(warm.expense, 100_000)
        var reports = [UInt64](), previews = [UInt64](), commits = [UInt64]()
        for i in 0..<20 {
            let start = DispatchTime.now().uptimeNanoseconds
            let summary = try await service.report()
            reports.append(DispatchTime.now().uptimeNanoseconds - start)
            XCTAssertEqual(summary.expense, 100_000 + Int64(i))
            let preparing = DispatchTime.now().uptimeNanoseconds
            let ticket = try await service.prepare(changes(1, book: journal.bookID))
            previews.append(DispatchTime.now().uptimeNanoseconds - preparing)
            let saving = DispatchTime.now().uptimeNanoseconds
            _ = try await service.confirmFromNativeView(ticket)
            commits.append(DispatchTime.now().uptimeNanoseconds - saving)
        }
        let final = try await service.report()
        XCTAssertEqual(final.expense, 100_020)
        let box = try AES.GCM.SealedBox(combined: Data(contentsOf: file))
        let raw = try AES.GCM.open(box, using: key, authenticating: session.storageBinding)
        let saved = try JSONDecoder().decode(Journal.self, from: raw)
        XCTAssertEqual(saved.ledger.transactions.count, 100_020)
        XCTAssertEqual(try saved.summary(), final)
        distribution("report", reports)
        distribution("preview", previews)
        distribution("confirm", commits)
    }
}
#endif
