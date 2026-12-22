#if FINANCE_ISOLATED_TESTS
import XCTest
import CryptoKit
@testable import FinanceCore

final class ManualPostingTests: XCTestCase, @unchecked Sendable {
    private struct Base: Decodable {
        let accounts: [String: AccountKind]
        let transactions: [Posting]
    }

    private func sample() throws -> (Journal, [Posting]) {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "budgets-v1", withExtension: "json"))
        let base = try JSONDecoder().decode(Base.self, from: Data(contentsOf: url))
        var accounts = base.accounts
        accounts["cash"] = .asset
        accounts["card"] = .liability
        accounts["salary"] = .income
        accounts["equity"] = .equity
        return (Journal(currency: .CNY, timezone: "Asia/Shanghai", accounts: accounts, liquid: ["bank", "cash"]), base.transactions)
    }

    func testSplitExpenseAndRemainingRefund() throws {
        var (book, rows) = try sample()
        let expense = Booking(account: "bank", counterparty: "food", amount: "40.00", date: rows[0].business_date,
                              extra: [.init(account: "shopping", amount: "20.00")])
        let purchase = try expense.command(in: book)
        let tx = try XCTUnwrap(purchase.changes.first?.replacement)
        XCTAssertEqual(tx.entries, rows[0].entries)
        XCTAssertNil(tx.strong_key)
        _ = try book.apply(purchase, sync: false)
        var refund = Booking(kind: .refund, account: "bank", counterparty: "food", amount: "10",
                             date: rows[1].business_date, original: tx.id)
        let credit = try refund.command(in: book)
        XCTAssertEqual(credit.changes.first?.replacement?.entries, rows[1].entries)
        _ = try book.apply(credit, sync: false)
        refund.amount = "30"
        _ = try refund.command(in: book)
        refund.amount = "30.01"
        XCTAssertThrowsError(try refund.command(in: book))
        refund.amount = "1"
        refund.original = financeID()
        XCTAssertThrowsError(try refund.command(in: book))
        refund.kind = .expense
        XCTAssertThrowsError(try refund.command(in: book))
    }

    func testPrincipalFeesAndValidation() throws {
        var book = try sample().0
        func form(_ kind: Booking.Kind, _ account: String, _ amount: String, _ fee: String? = nil) -> ManualPosting {
            var lines = [ManualPosting.Line(account: account, minor: amount)]
            if let fee { lines.append(.init(account: "food", minor: fee)) }
            return ManualPosting(kind: kind, funding: "bank", date: "2024-01-04", lines: lines)
        }
        for entry in [form(.income, "salary", "30000"), form(.transfer, "cash", "2000", "20"),
                      form(.repayment, "card", "3000", "30")] {
            let mutation = try entry.command(in: book)
            _ = try book.apply(mutation, sync: false)
        }
        let report = try book.summary()
        XCTAssertEqual(report.income, 30000)
        XCTAssertEqual(report.expense, 50)
        XCTAssertEqual(report.balances["bank"], 24950)
        XCTAssertEqual(report.balances["cash"], 2000)
        XCTAssertEqual(report.balances["card"], 3000)
        for invalid in [form(.expense, "equity", "1"), form(.transfer, "bank", "1"),
                        form(.transfer, "card", "1"), form(.repayment, "cash", "1"),
                        form(.transfer, "cash", String(Int64.max), "1"), form(.expense, "food", "01"),
                        form(.income, "salary", "1", "2")] {
            XCTAssertThrowsError(try invalid.command(in: book))
        }
        for count in [0, 101] {
            let lines = Array(repeating: ManualPosting.Line(account: "food", minor: "1"), count: count)
            XCTAssertThrowsError(try ManualPosting(kind: .expense, funding: "bank", date: "2024-01-01", lines: lines).command(in: book))
        }
        book.archived.insert("food")
        XCTAssertThrowsError(try form(.expense, "food", "1").command(in: book))
    }

    func testRefundReceiptIsCountedExactlyOnce() throws {
        var book=Journal(currency:.CNY,timezone:"Asia/Shanghai",accounts:["bank":.asset,"pending":.liability,"food":.expense,"other":.expense],liquid:["bank"])
        let original=try ManualPosting(kind:.expense,funding:"bank",date:"2024-02-10",lines:[.init(account:"food",minor:"10000")]).command(in:book)
        _=try book.apply(original,sync:false)
        let id=try XCTUnwrap(original.changes.first?.txID)
        let deposit=try book.depositRefund("2024-02-11",asset:"bank",liability:"pending",amount:"30")
        XCTAssertThrowsError(try book.apply(deposit,sync:true))
        XCTAssertThrowsError(try PostingOutbox.packet(deposit,operation:financeID()))
        _=try book.apply(deposit,sync:false)
        let pending=try book.summary()
        XCTAssertEqual(pending.expense,10000)
        XCTAssertEqual(pending.income,0)
        XCTAssertEqual(pending.balances["bank"],-7000)
        XCTAssertEqual(pending.balances["pending"],-3000)
        let receipt=try XCTUnwrap(book.unclaimedRefunds.first?.id)
        let wrong=try book.matchRefund(receipt,purchase:id,expense:"other")
        XCTAssertThrowsError(try book.apply(wrong,sync:false))
        let match=try book.matchRefund(receipt,purchase:id,expense:"food")
        _=try book.apply(match,sync:false)
        let copy=try JSONDecoder().decode(Journal.self,from:JSONEncoder().encode(book)).verifiedReplay()
        XCTAssertTrue(copy.unclaimedRefunds.isEmpty)
        XCTAssertThrowsError(try copy.matchRefund(receipt,purchase:id,expense:"food"))
        for locked in [id,receipt,match.changes[0].txID] {
            let void=Mutation(requestID:financeID(),bookID:book.bookID,currency:.CNY,
                              changes:[Revision(txID:locked,parent:book.heads[locked],replacement:nil)])
            XCTAssertThrowsError(try book.apply(void,sync:false))
        }
        let final=try copy.summary()
        XCTAssertEqual(final.expense,7000)
        XCTAssertEqual(final.income,0)
        XCTAssertEqual(final.balances["bank"],-7000)
        XCTAssertEqual(final.balances["pending"],0)
    }

    func testSourceBoundCorrectionAndSeparateReversalConfirmation() async throws {
        var (book, rows) = try sample()
        rows[0].strong_key = "synthetic"
        rows[0].paymentChannel = "本机钱包"
        rows[0].privateMerchant = "原商户"
        let first = Revision(txID: rows[0].id, parent: nil, replacement: rows[0])
        _ = try book.apply(Mutation(requestID: financeID(), bookID: book.bookID, currency: .CNY, changes: [first]), sync: false)
        let match = try XCTUnwrap(PostingSearch().results(in: book).first)
        var edit = try Booking.edit(match, in: book)
        XCTAssertEqual(edit.privateMerchant,"原商户")
        XCTAssertEqual(edit.paymentChannel,"本机钱包")
        edit.privateMerchant=String(repeating:"甲",count:81)
        XCTAssertThrowsError(try edit.command(in:book))
        edit.privateMerchant="新商户"
        edit.extra[0].amount = "22"
        let change = try edit.command(in: book)
        XCTAssertEqual(change.changes.first?.replacement?.strong_key, rows[0].strong_key)
        XCTAssertEqual(change.changes.first?.parent, book.heads[rows[0].id])
        let scope = FinanceSession.Scope(owner: "42", device: "d", session: "s", epoch: "1", generation: 1)
        let session = try FinanceSession(scope: scope, foreground: true, unlocked: true, writable: true)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(financeID())
        defer { try? FileManager.default.removeItem(at: file) }
        let service = FinanceService(isolated: book, file: file, session: session, testKey: SymmetricKey(size: .bits256))
        let preview = try await service.prepare(change)
        XCTAssertEqual(preview.before.expense, 6000)
        XCTAssertEqual(preview.after.expense, 6200)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        _ = try await service.confirmFromNativeView(preview)
        let saved = try await service.snapshot()
        XCTAssertThrowsError(try edit.command(in: saved))
        let current = try XCTUnwrap(PostingSearch(strongKey: "synthetic").results(in: saved).first)
        XCTAssertEqual(current.posting.privateMerchant,"新商户")
        XCTAssertEqual(try PostingSearch(paymentChannel:"本机钱包").results(in:saved).count,1)
        XCTAssertEqual(current.versions.first?.replacement?.privateMerchant,"原商户")
        XCTAssertTrue(try PostingSearch(privateMerchant:"原商户").results(in:saved).isEmpty)
        XCTAssertEqual(try PostingSearch(privateMerchant:"新商户").results(in:saved).count,1)
        let undo = try await service.prepare(current.reversal(in: saved))
        await service.cancel()
        do { _ = try await service.confirmFromNativeView(undo); XCTFail() } catch FinanceError.stale {}
        let stillSaved = try await service.snapshot()
        XCTAssertEqual(try stillSaved.summary().expense, 6200)
        let confirmed = try await service.prepare(current.reversal(in: saved))
        _ = try await service.confirmFromNativeView(confirmed)
        let final = try await service.snapshot()
        XCTAssertEqual(try final.verifiedReplay().summary().expense, 0)
    }
}
#endif
