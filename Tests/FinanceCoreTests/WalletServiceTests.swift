#if FINANCE_ISOLATED_TESTS
import XCTest
import CryptoKit
@testable import FinanceCore

final class WalletServiceTests: XCTestCase, @unchecked Sendable {
    func testPickerSessionReviewAndReceipt() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(financeID())
        defer { try? FileManager.default.removeItem(at: file) }
        let url = try XCTUnwrap(Bundle.module.url(forResource: "wechat-v1", withExtension: "csv"))
        let bytes = try Data(contentsOf: url)
        let sample = Journal(currency: .CNY, timezone: "Asia/Shanghai",
                             accounts: ["bank": .asset, "food": .expense], liquid: ["bank"])
        let scope = FinanceSession.Scope(owner: "42", device: "d", session: "s", epoch: "1", generation: 1)
        let session = try FinanceSession(scope: scope, foreground: true, unlocked: true, writable: true)
        let disabled = FinanceService(isolated: sample, file: file, session: session)
        do { _ = try await disabled.syntheticWallet(bytes); XCTFail() } catch FinanceError.denied {}
        let service = FinanceService(isolated: sample, file: file, session: session, sourceKey: SymmetricKey(size: .bits256))
        let map = WalletMapping(sourceAccount: "wallet01", expense: "food", channels: ["绑定卡": "bank"])
        let selection = try await service.syntheticWallet(bytes)
        XCTAssertEqual(selection.channels.count, 2)
        let first = try await service.reviewWallet(id: selection.id, mapping: map)
        let draft = try XCTUnwrap(first.approval)
        await service.cancel()
        do { _ = try await service.confirmFromNativeView(draft); XCTFail() } catch FinanceError.stale {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        let second = try await service.syntheticWallet(bytes)
        let review = try await service.reviewWallet(id: second.id, mapping: map)
        let approved = try XCTUnwrap(review.approval)
        let receipt = try await service.confirmFromNativeView(approved)
        let retry = try await service.syntheticWallet(bytes)
        let result = try await service.reviewWallet(id: retry.id, mapping: map)
        XCTAssertEqual(result.previous, receipt)
        XCTAssertNil(result.approval)
        let state = try await service.snapshot()
        XCTAssertEqual(state.history.count, 1)
        XCTAssertEqual(try state.summary().expense, 7600)
        let stale = try await service.syntheticWallet(bytes)
        session.revoke()
        do { _ = try await service.reviewWallet(id: stale.id, mapping: map); XCTFail() } catch FinanceError.denied {}
    }
}
#endif
