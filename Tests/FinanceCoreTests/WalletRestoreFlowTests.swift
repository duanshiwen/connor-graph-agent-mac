#if FINANCE_ISOLATED_TESTS
import CryptoKit
import XCTest
@testable import FinanceCore

final class WalletRestoreFlowTests: XCTestCase, @unchecked Sendable {
    func testApprovedWorkbookBankReimportAndReadOnlyRecovery() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(financeID())
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("ledger.sealed")
        let local = SymmetricKey(size: .bits256)
        let source = SymmetricKey(data: Data(0..<32))

        func open(_ generation: UInt64) throws -> FinanceService {
            let scope = FinanceSession.Scope(owner: "42", device: "test", session: financeID(), epoch: "1", generation: generation)
            let access = try FinanceSession(scope: scope, foreground: true, unlocked: true, writable: true)
            let journal = try access.authorized {
                if generation == 1 {
                    return Journal(currency: .CNY, timezone: "Asia/Shanghai",
                                   accounts: ["bank": .asset, "food": .expense], liquid: ["bank"])
                }
                let box = try AES.GCM.SealedBox(combined: Data(contentsOf: file))
                let bytes = try AES.GCM.open(box, using: local, authenticating: access.storageBinding)
                return try JSONDecoder().decode(Journal.self, from: bytes).verifiedReplay()
            }
            return FinanceService(isolated: journal, file: file, session: access, sourceKey: source, testKey: local)
        }

        func review(_ service: FinanceService, _ data: Data, _ channel: String) async throws -> WalletReview {
            let selection = try await service.syntheticWallet(data)
            let mapping = WalletMapping(sourceAccount: "wallet01", expense: "food", channels: [channel: "bank"])
            return try await service.reviewWallet(id: selection.id, mapping: mapping)
        }

        let vectorsURL = try XCTUnwrap(Bundle.module.url(forResource: "workbook-v1", withExtension: "json"))
        let vectors = try JSONDecoder().decode([String: Data].self, from: Data(contentsOf: vectorsURL))
        let workbook = try XCTUnwrap(vectors["valid"])
        let bank = try Data(contentsOf: XCTUnwrap(Bundle.module.url(forResource: "bank-v1", withExtension: "csv")))
        let first = try open(1)
        let wallet = try await review(first, workbook, "绑定卡")
        XCTAssertEqual(wallet.rows.added, [4, 5])
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        let walletReceipt = try await first.confirmFromNativeView(XCTUnwrap(wallet.approval))
        let reconciliation = try await review(first, bank, "银行")
        XCTAssertEqual(reconciliation.rows.preview.duplicates, [2, 3, 4])
        XCTAssertEqual(reconciliation.rows.added, [7])
        let before = try await first.report()
        XCTAssertEqual(before.expense, 7600)
        let bankReceipt = try await first.confirmFromNativeView(XCTUnwrap(reconciliation.approval))
        let after = try await first.report()
        XCTAssertEqual(after.expense - before.expense, 1600)
        XCTAssertEqual(after.expense, 9200)
        XCTAssertEqual(after.balances["bank"], -9200)
        await first.lock()

        let saved = try Data(contentsOf: file)
        let second = try open(2)
        for (data, channel, receipt) in [(workbook, "绑定卡", walletReceipt), (bank, "银行", bankReceipt)] {
            let retry = try await review(second, data, channel)
            XCTAssertTrue(retry.rows.added.isEmpty)
            XCTAssertNil(retry.approval)
            XCTAssertEqual(retry.previous, receipt)
        }
        let export = try await second.beginLocalBackup()
        let archive = try await second.confirmLocalBackup(id: export.id, reentered: export.material)
        let draft = try await second.prepareReadOnlyRestore(archive, material: export.material)
        XCTAssertEqual(draft.preview.postingCount, 3)
        XCTAssertEqual(draft.preview.operationCount, 2)
        let pending = try await second.readOnlyCopies()
        XCTAssertTrue(pending.isEmpty)
        try await second.confirmReadOnlyRestore(id: draft.id)
        await second.lock()

        let third = try open(3)
        let restored = try await third.openReadOnlyCopy(id: draft.id, material: export.material)
        XCTAssertEqual(restored.summary.sources.count, 3)
        XCTAssertFalse(restored.summary.missingMappings)
        XCTAssertEqual(restored.summary.mappings.count, 2)
        XCTAssertEqual(restored.summary.mappings.first?.value.channels["银行"], "bank")
        let selected = try await third.syntheticWallet(workbook)
        let current = try await third.snapshot()
        let candidates = current.suggestedMappings(selected)
        XCTAssertEqual(candidates.count, 1)
        XCTAssertEqual(candidates.first?.value.sourceAccount, "wallet01")
        XCTAssertEqual(restored.summary.bankTargets.count, 2)
        XCTAssertEqual(restored.summary.sources, draft.preview.sources)
        XCTAssertEqual(restored.summary.bankTargets, draft.preview.bankTargets)
        XCTAssertTrue(restored.summary.pendingOperations.isEmpty)
        XCTAssertEqual(restored.statement, after)
        XCTAssertEqual(restored.statement.expense, 9200)
        XCTAssertEqual(restored.statement.balances["bank"], -9200)
        XCTAssertEqual(try Data(contentsOf: file), saved)
    }
}
#endif
