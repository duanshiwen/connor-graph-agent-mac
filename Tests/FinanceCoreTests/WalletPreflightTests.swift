#if FINANCE_ISOLATED_TESTS
import CryptoKit
import XCTest
@testable import FinanceCore

final class WalletPreflightTests: XCTestCase, @unchecked Sendable {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(financeID())
    private let mapping = WalletMapping(sourceAccount: "wallet01", expense: "food", channels: ["绑定卡": "bank"])
    private let key = SymmetricKey(size: .bits256)
    private let journal = Journal(currency: .CNY, timezone: "Asia/Shanghai",
                                  accounts: ["food": .expense, "bank": .asset], liquid: ["bank"])

    private struct Vector: Decodable {
        let rows, size, bytes: Int
        let header, template, sha256, totalMinor: String

        func csv(_ range: ClosedRange<Int>, duplicate: Bool = false) -> Data {
            var text = header + "\n"
            for index in range {
                let n = duplicate && index == range.upperBound ? range.lowerBound : index
                text += template.replacingOccurrences(of: "{n}", with: String(format: "%05d", n)) + "\n"
            }
            return Data(text.utf8)
        }
    }

    private func vector() throws -> Vector {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "import-resume-v1", withExtension: "json"))
        return try JSONDecoder().decode(Vector.self, from: Data(contentsOf: url))
    }

    private func open() throws -> FinanceService {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let scope = FinanceSession.Scope(owner: "42", device: "d", session: financeID(), epoch: "1", generation: 1)
        let session = try FinanceSession(scope: scope, foreground: true, unlocked: true, writable: true)
        return FinanceService(isolated: journal, file: root.appendingPathComponent("ledger"), session: session,
                              sourceKey: SymmetricKey(data: Data(repeating: 3, count: 32)), testKey: key)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    func testInterruptedPreflightAndAtomicImport() async throws {
        let v = try vector(), data = v.csv(1...v.rows)
        XCTAssertEqual(data.count, v.bytes)
        XCTAssertEqual(SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined(), v.sha256)
        let start = ContinuousClock.now
        let first = try open()
        let selection = try await first.syntheticWallet(data)
        var progress = try await first.beginWalletCheck(id: selection.id, mapping: mapping)
        for _ in 0..<3 { progress = try await first.checkWalletPage(progress) }
        XCTAssertEqual(progress.checked, v.size * 3)
        do { _ = try await first.finishWalletCheck(progress); XCTFail() } catch FinanceError.stale {}
        try await first.pauseWalletCheck(progress.id)
        do { _ = try await first.checkWalletPage(progress); XCTFail() } catch FinanceError.stale {}
        await first.lock()
        let files = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        XCTAssertEqual(files.count, 1)
        let bytes = try Data(contentsOf: XCTUnwrap(files.first))
        XCTAssertLessThan(bytes.count, 1024)
        for field in [v.header, "B00001", mapping.sourceAccount, "绑定卡", "1500", v.sha256] {
            XCTAssertNil(bytes.range(of: Data(field.utf8)))
        }
        let interrupted = start.duration(to: .now)
        let next = try open()
        let wrong = try await next.syntheticWallet(v.csv(1...(v.rows - 1)))
        do { _ = try await next.beginWalletCheck(id: wrong.id, mapping: mapping); XCTFail() } catch FinanceError.stale {}
        let selected = try await next.syntheticWallet(data)
        let different = WalletMapping(sourceAccount: "different", expense: mapping.expense, channels: mapping.channels)
        do { _ = try await next.beginWalletCheck(id: selected.id, mapping: different); XCTFail() } catch FinanceError.stale {}
        let resume = ContinuousClock.now
        let saved = try await next.pausedWallet()
        XCTAssertEqual(saved, progress)
        progress = try await next.beginWalletCheck(id: selected.id, mapping: mapping)
        XCTAssertEqual(progress.checked, v.size * 3)
        var pages = 0
        while !progress.complete { progress = try await next.checkWalletPage(progress); pages += 1 }
        XCTAssertEqual(pages, (v.rows + v.size - 1) / v.size - 3)
        let checked = ContinuousClock.now
        let initial = try await next.snapshot()
        XCTAssertTrue(initial.history.isEmpty)
        let review = try await next.finishWalletCheck(progress)
        let ready = ContinuousClock.now
        let untouched = try await next.snapshot()
        XCTAssertTrue(untouched.history.isEmpty)
        XCTAssertEqual(review.rows.added.count, v.rows)
        let approval = try XCTUnwrap(review.approval)
        let id = try await next.confirmFromNativeView(approval)
        let committed = ContinuousClock.now
        let retry = try await next.confirmFromNativeView(approval)
        XCTAssertEqual(id, retry)
        let final = try await next.snapshot()
        XCTAssertEqual(final.history.count, 1)
        XCTAssertEqual(final.ledger.transactions.count, v.rows)
        XCTAssertEqual(String(try final.summary().expense), v.totalMinor)
        let again = try await next.syntheticWallet(data)
        let duplicate = try await next.reviewWallet(id: again.id, mapping: mapping)
        XCTAssertEqual(duplicate.previous, id)
        XCTAssertTrue(duplicate.rows.added.isEmpty)
        XCTAssertEqual(duplicate.rows.preview.duplicates.count, v.rows)
        XCTAssertNil(duplicate.approval)
        let savedAfter = try await next.pausedWallet()
        XCTAssertNil(savedAfter)
        print("WalletResume initial=\(interrupted) remaining=\(resume.duration(to: checked)) preview=\(checked.duration(to: ready)) confirm=\(ready.duration(to: committed))")
    }

    @MainActor
    func testNativePreflightPauseCancelAndConfirm() async throws {
        let v = try vector(), data = v.csv(1...(v.size + 1))
        let model = FinanceViewModel(service: try open())
        await model.refresh()
        try await model.selectSyntheticWallet(data)
        await model.beginPreflight(mapping)
        let first = try XCTUnwrap(model.walletProgress)
        await model.stopPreflight(first.id, discard: false)
        XCTAssertEqual(model.walletPaused, first)
        XCTAssertNil(model.walletSelection)
        await model.stopPreflight(first.id, discard: true)
        XCTAssertNil(model.walletPaused)
        try await model.selectSyntheticWallet(data)
        await model.beginPreflight(mapping)
        let next = try XCTUnwrap(model.walletProgress)
        await model.advancePreflight(next.id)
        XCTAssertEqual(model.walletProgress?.checked, v.size + 1)
        XCTAssertNil(model.preview)
        await model.finishPreflight()
        XCTAssertEqual(model.walletReview?.rows.added.count, v.size + 1)
        XCTAssertTrue(model.journal?.history.isEmpty == true)
        XCTAssertNotNil(model.preview)
        await model.confirm()
        XCTAssertEqual(model.journal?.history.count, 1)
        model.lock()
        XCTAssertNil(model.walletProgress)
        XCTAssertNil(model.walletPaused)
    }

    func testCancelRevocationPartialPageAndDuplicateAcrossPages() async throws {
        let v = try vector(), data = v.csv(1...(v.size + 1), duplicate: true)
        let service = try open()
        let first = try await service.syntheticWallet(data)
        let start = try await service.beginWalletCheck(id: first.id, mapping: mapping)
        let page = try await service.checkWalletPage(start)
        try await service.cancelWalletCheck(page.id)
        let missing = try await service.pausedWallet()
        XCTAssertNil(missing)
        do { _ = try await service.checkWalletPage(page); XCTFail() } catch FinanceError.stale {}
        let selection = try await service.syntheticWallet(data)
        let fresh = try await service.beginWalletCheck(id: selection.id, mapping: mapping)
        XCTAssertEqual(fresh.checked, 0)
        let checked = try await service.checkWalletPage(fresh)
        service.session.revoke()
        do { _ = try await service.checkWalletPage(checked); XCTFail() } catch FinanceError.locked {}
        let other = try open()
        let reopened = try await other.syntheticWallet(data)
        let resumed = try await other.beginWalletCheck(id: reopened.id, mapping: mapping)
        XCTAssertEqual(resumed.checked, v.size)
        do { try await other.cancelWalletCheck(checked.id); XCTFail() } catch FinanceError.stale {}
        let last = try await other.checkWalletPage(resumed)
        XCTAssertEqual(last.checked, v.size + 1)
        let review = try await other.finishWalletCheck(last)
        XCTAssertEqual(review.rows.added.count, v.size)
        XCTAssertEqual(review.rows.preview.duplicates.count, 1)
        await other.cancel()
        let state = try await other.snapshot()
        XCTAssertTrue(state.history.isEmpty)
    }
}
#endif
