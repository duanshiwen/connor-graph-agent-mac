import XCTest
import CryptoKit
@testable import FinanceCore

final class BankTests: XCTestCase, @unchecked Sendable {
    private func fixture(_ name: String) throws -> Data {
        try Data(contentsOf: XCTUnwrap(Bundle.module.url(forResource: name, withExtension: "csv")))
    }

    func testBankRequiresExactActiveWalletMatch() throws {
        let bytes = try fixture("bank-v1")
        let key = SymmetricKey(data: Data(0..<32))
        var journal = Journal(currency: .CNY, timezone: "Asia/Shanghai",
                              accounts: ["bank": .asset, "other": .asset, "food": .expense], liquid: ["bank"])
        func preview(_ account: String = "bank", source: String = "wallet01", date: String = "2024-02-29") throws -> StatementCSV.WalletPreview {
            let data = Data(String(decoding: bytes, as: UTF8.self).replacingOccurrences(of: "2024-02-29", with: date).utf8)
            return try StatementCSV.walletPreview(data, sourceAccount: source, channels: ["银行": account],
                                                 expense: "food", journal: journal, sourceKey: key)
        }
        let first = try preview()
        XCTAssertEqual(first.added, [7])
        XCTAssertEqual(first.preview.review.prefix(2), [2,3])
        XCTAssertThrowsError(try preview("bad:id"))
        let wallet = try StatementCSV.walletPreview(fixture("wechat-v1"), sourceAccount: "wallet01", channels: ["绑定卡": "bank"],
                                                    expense: "food", journal: journal, sourceKey: key)
        _ = try journal.apply(wallet.preview.command, sync: false)
        XCTAssertEqual(try preview(source: "wallet02").preview.review.prefix(2), [2,3])
        XCTAssertEqual(try preview("other").preview.review.prefix(2), [2,3])
        XCTAssertEqual(try preview(date: "2024-02-28").preview.review.prefix(2), [2,3])
        let p = try preview()
        XCTAssertEqual(p.added, [7])
        XCTAssertEqual(p.preview.duplicates, [2,3,4])
        XCTAssertEqual(p.preview.review, [5,6,8,9,12])
        XCTAssertEqual(p.preview.invalid, [10,11])
        XCTAssertEqual(p.excluded, [13])
        _ = try journal.apply(p.preview.command, sync: false)
        XCTAssertEqual(try journal.summary().expense, 9200)
        XCTAssertTrue(try preview().added.isEmpty)
        XCTAssertEqual(try preview("other").added, [7])
        let id = try XCTUnwrap(wallet.preview.command.changes.first?.txID)
        let undo = Revision(txID: id, parent: journal.heads[id], replacement: nil)
        _ = try journal.apply(Mutation(requestID: financeID(), bookID: journal.bookID, currency: .CNY, changes: [undo]), sync: false)
        XCTAssertEqual(try preview().preview.review.first, 2)
        XCTAssertTrue(try preview().added.isEmpty)
    }

    #if FINANCE_ISOLATED_TESTS
    func testSelectedSourcesStayPrivateUntilReadAndConfirmation() async throws {
        let bytes=try fixture("bank-v1")
        let file=FileManager.default.temporaryDirectory.appendingPathComponent(financeID())
        defer { try? FileManager.default.removeItem(at:file) }
        let sample=Journal(currency:.CNY,timezone:"Asia/Shanghai",accounts:["bank":.asset,"food":.expense],liquid:["bank"])
        let scope=FinanceSession.Scope(owner:"42",device:"d",session:"s",epoch:"1",generation:1)
        let session=try FinanceSession(scope:scope,foreground:true,unlocked:true,writable:true,reviewDraftEnabled:true)
        let service=FinanceService(isolated:sample,file:file,session:session,sourceKey:SymmetricKey(size:.bits256),testKey:SymmetricKey(size:.bits256))
        let map=WalletMapping(sourceAccount:"wallet01",expense:"food",channels:["银行":"bank"])
        let source=FinanceService.SelectedSource.wallet(file:"pick",mapping:"map",account:"fund",localAccount:"bank",channels:map,read:{ bytes })
        let raw=#"{"tool":"finance.import.preview","arguments":{"book_id":"book","file_ref":"pick","mapping_id":"map","account_id":"fund"}}"#
        for bad in [raw.replacingOccurrences(of:"fund",with:"other"),raw.replacingOccurrences(of:"\"pick\"",with:"\"pick\",\"file_ref\":\"pick\"")] {
            let grant=try await service.authorizeSelection(scope:scope,book:sample.bookID,alias:"book",revision:0,source:source)
            let result=await service.requestSelection(Data(bad.utf8),grant:grant)
            XCTAssertEqual(result.status,"DENIED")
        }
        let document=try await service.authorizeSelection(scope:scope,book:sample.bookID,alias:"book",revision:0,source:.document(file:"pick",read:{ bytes }))
        let req=Data(#"{"tool":"finance.document.prepare","arguments":{"book_id":"book","file_ref":"pick"}}"#.utf8)
        let card=await service.requestSelection(req,grant:document)
        guard case let .original(preview)=try await service.readSelectionOnce(XCTUnwrap(card.card_ref),grant:document) else { return XCTFail() }
        await service.revokeSelection(document)
        do { try await service.confirmOriginal(preview.id); XCTFail() } catch {}
        let grant=try await service.authorizeSelection(scope:scope,book:sample.bookID,alias:"book",revision:0,source:source)
        let result=await service.requestSelection(Data(raw.utf8),grant:grant)
        let retry=await service.requestSelection(Data(raw.utf8),grant:grant)
        XCTAssertEqual(retry.status,"DENIED")
        guard case let .wallet(review)=try await service.readSelectionOnce(XCTUnwrap(result.card_ref),grant:grant) else { return XCTFail() }
        XCTAssertFalse(FileManager.default.fileExists(atPath:file.path))
        _=try await service.confirmFromNativeView(XCTUnwrap(review.approval))
        let state=try await service.snapshot()
        XCTAssertEqual(try state.summary().expense,1600)
    }

    func testBankReceipt() async throws {
        let bytes = try fixture("bank-v1")
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(financeID())
        defer { try? FileManager.default.removeItem(at: file) }
        let sample = Journal(currency: .CNY, timezone: "Asia/Shanghai", accounts: ["bank": .asset, "food": .expense], liquid: ["bank"])
        let scope = FinanceSession.Scope(owner: "42", device: "d", session: "s", epoch: "1", generation: 1)
        let session = try FinanceSession(scope: scope, foreground: true, unlocked: true, writable: true)
        let key = SymmetricKey(size: .bits256), source = SymmetricKey(size: .bits256)
        let service = FinanceService(isolated: sample, file: file, session: session, sourceKey: source, testKey: key)
        let map = WalletMapping(sourceAccount: "wallet01", expense: "food", channels: ["银行": "bank"])
        let selected = try await service.syntheticWallet(bytes)
        XCTAssertEqual(selected.channels, ["银行"])
        let review = try await service.reviewWallet(id: selected.id, mapping: map)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        let receipt = try await service.confirmFromNativeView(XCTUnwrap(review.approval))
        let state = try await service.snapshot()
        XCTAssertEqual(try state.summary().expense, 1600)
        let retry = try await service.syntheticWallet(bytes)
        let result = try await service.reviewWallet(id: retry.id, mapping: map)
        XCTAssertEqual(result.previous, receipt)
        XCTAssertNil(result.approval)
        XCTAssertEqual(state.bankRecords.count, 2)
        let bank = try XCTUnwrap(state.bankRecords.values.first { $0.line == 2 }).bank
        XCTAssertThrowsError(try state.bankDecision(bank))
        let wallet = try await service.syntheticWallet(fixture("wechat-v1"))
        let walletReview = try await service.reviewWallet(id: wallet.id, mapping: WalletMapping(
            sourceAccount: "wallet01", expense: "food", channels: ["绑定卡": "bank"]))
        _ = try await service.confirmFromNativeView(XCTUnwrap(walletReview.approval))
        let current = try await service.snapshot()
        let link = try current.bankDecision(bank)
        let draft = try await service.prepare(link)
        _ = try await service.confirmFromNativeView(draft)
        func reopen() throws -> Journal {
            let box = try AES.GCM.SealedBox(combined: Data(contentsOf: file))
            let raw = try AES.GCM.open(box, using: key, authenticating: session.storageBinding)
            return try JSONDecoder().decode(Journal.self, from: raw).verifiedReplay()
        }
        let linked = try reopen()
        XCTAssertNotNil(linked.bankRecords[bank]?.target)
        XCTAssertEqual(try linked.summary().expense, 9200)
        let revoke = try await service.prepare(linked.bankDecision(bank))
        _ = try await service.confirmFromNativeView(revoke)
        var revoked = try reopen()
        XCTAssertNil(revoked.bankRecords[bank]?.target)
        XCTAssertEqual(try revoked.summary().expense, 9200)
        let again = try await service.syntheticWallet(bytes)
        let checked = try await service.reviewWallet(id: again.id, mapping: map)
        XCTAssertNil(checked.approval)
        var stale = try revoked.bankDecision(bank)
        stale.bankEvidence?[0].revision = 0
        XCTAssertThrowsError(try revoked.apply(stale, sync: false))
    }
    #endif
}
