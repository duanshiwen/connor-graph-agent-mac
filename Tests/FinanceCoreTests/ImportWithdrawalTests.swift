#if FINANCE_ISOLATED_TESTS
import XCTest
import CryptoKit
@testable import FinanceCore

final class ImportWithdrawalTests: XCTestCase, @unchecked Sendable {
    private final class Clock: @unchecked Sendable {
        private let mutex = NSLock()
        private var instant = ContinuousClock.now
        func now() -> ContinuousClock.Instant { mutex.withLock { instant } }
        func expire() { mutex.withLock { instant = instant.advanced(by: .seconds(300)) } }
    }
    private let clock = Clock()
    private let key = SymmetricKey(size: .bits256)
    private let file = FileManager.default.temporaryDirectory.appendingPathComponent(financeID())

    private func make() throws -> FinanceService {
        let journal = Journal(currency: .CNY, timezone: "Asia/Shanghai", accounts: ["bank": .asset, "food": .expense], liquid: ["bank"])
        let scope = FinanceSession.Scope(owner: "42", device: "d", session: "s", epoch: "1", generation: 1)
        let session = try FinanceSession(scope: scope, foreground: true, unlocked: true, writable: true)
        return FinanceService(isolated: journal, file: file, session: session, sourceKey: SymmetricKey(size: .bits256),
                              testKey: key, now: { self.clock.now() })
    }

    private func load(_ service: FinanceService, bank: Bool = false) async throws -> String {
        let url = try XCTUnwrap(Bundle.module.url(forResource: bank ? "bank-v1" : "wechat-v1", withExtension: "csv"))
        let selection = try await service.syntheticWallet(Data(contentsOf: url))
        let map = WalletMapping(sourceAccount: "wallet01", expense: "food", channels: [bank ? "银行" : "绑定卡": "bank"])
        let review = try await service.reviewWallet(id: selection.id, mapping: map)
        return try await service.confirmFromNativeView(XCTUnwrap(review.approval))
    }

    private func draft(_ service: FinanceService, _ id: String, _ revision: Int) async throws -> FinanceService.Preview {
        let (_, approval) = try await service.reviewWithdrawal(id, revision: revision)
        return try XCTUnwrap(approval)
    }

    func testStaleExpiredCancelledAndEditedImport() async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let service = try make()
        let batch = try await load(service)
        let original = try await service.snapshot()
        let cancelled = try await draft(service, batch, 1)
        await service.cancel()
        do { _ = try await service.confirmFromNativeView(cancelled); XCTFail() } catch FinanceError.stale {}
        let expired = try await draft(service, batch, 1)
        clock.expire()
        do { _ = try await service.confirmFromNativeView(expired); XCTFail() } catch FinanceError.stale {}
        let stale = try await draft(service, batch, 1)
        let row = try XCTUnwrap(PostingSearch().results(in: original).first)
        var edit = try Booking.edit(row, in: original)
        edit.amount = "40.00"
        let correction = try await service.prepare(edit.command(in: original))
        _ = try await service.confirmFromNativeView(correction)
        do { _ = try await service.confirmFromNativeView(stale); XCTFail() } catch FinanceError.stale {}
        do { _ = try await service.prepare(stale.command); XCTFail() } catch FinanceError.stale {}
        let preview = try await draft(service, batch, 2)
        XCTAssertEqual(preview.command.withdrawal?.review, [row.id])
        XCTAssertEqual(preview.command.changes.count, 1)
        XCTAssertEqual(preview.after.expense, 4000)
        let receipt = try await service.confirmFromNativeView(preview)
        let again = try await service.confirmFromNativeView(preview)
        XCTAssertEqual(receipt, again)
        let (review, next) = try await service.reviewWithdrawal(batch, revision: 3)
        XCTAssertNil(next)
        XCTAssertEqual(review.review, [row.id])
        let saved = try await service.snapshot()
        XCTAssertEqual(try saved.verifiedReplay().ledger.transactions.map(\.id), [row.id])
        XCTAssertThrowsError(try saved.withdrawal(receipt))
    }

    func testBankDetachAndIndependentPostingInOneCommit() async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let service = try make()
        let wallet = try await load(service)
        let before = try await service.snapshot()
        let batch = try await load(service, bank: true)
        let (blocked, unavailable) = try await service.reviewWithdrawal(wallet, revision: 2)
        XCTAssertEqual(blocked.review.count, 2)
        XCTAssertNil(unavailable)
        let preview = try await draft(service, batch, 2)
        XCTAssertEqual(preview.command.changes.count, 1)
        XCTAssertEqual(preview.command.bankEvidence?.count, 2)
        XCTAssertEqual(preview.after.expense, 7600)
        _ = try await service.confirmFromNativeView(preview)
        let box = try AES.GCM.SealedBox(combined: Data(contentsOf: file))
        let raw = try AES.GCM.open(box, using: key, authenticating: service.session.storageBinding)
        let saved = try JSONDecoder().decode(Journal.self, from: raw).verifiedReplay()
        XCTAssertEqual(saved.history.count, 3)
        XCTAssertEqual(saved.ledger, before.ledger)
        XCTAssertTrue(saved.bankRecords.values.allSatisfy { $0.target == nil })
        XCTAssertNil(try saved.withdrawal(batch).command)
        let bank = try XCTUnwrap(saved.bankRecords.keys.first)
        let link = try await service.prepare(saved.bankDecision(bank))
        _ = try await service.confirmFromNativeView(link)
        let (relinked, noTicket) = try await service.reviewWithdrawal(batch, revision: 4)
        XCTAssertEqual(relinked.review, [bank])
        XCTAssertNil(noTicket)
    }

    func testRefundAndOriginalAreProtected() async throws {
        defer { try? FileManager.default.removeItem(at: file) }
        let service = try make()
        let batch = try await load(service)
        var book = try await service.snapshot()
        let ids = book.ledger.transactions.map(\.id)
        let refund = Booking(kind: .refund, account: "bank", counterparty: "food", amount: "1", date: "2024-03-01", original: ids[0])
        _ = try book.apply(refund.command(in: book), sync: false)
        let link = try book.originalChange(financeID(), transaction: ids[1], attaching: true)
        _ = try book.apply(Mutation(requestID: financeID(), bookID: book.bookID, currency: .CNY, changes: [], originalLink: link), sync: false)
        let review = try book.withdrawal(batch)
        XCTAssertNil(review.command)
        XCTAssertEqual(Set(review.review), Set(ids))
        let preview = try await draft(service, batch, 1)
        service.session.revoke()
        do { _ = try await service.confirmFromNativeView(preview); XCTFail() } catch FinanceError.locked {}
    }
}
#endif
