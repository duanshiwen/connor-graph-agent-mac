import XCTest
@testable import ConnorGraphAppSupport

final class LedgerDialogueTests: XCTestCase {
    func testSharedHandoffWaitsForSyncAndConsumesLocalPreview() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder,withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = try AccountLedgerStore(url: folder.appendingPathComponent("shared.sqlite"),owner: { "owner" })
        let service = AccountLedgerService(store: store)
        let root = try service.createBook(name: "个人",currency: "CNY",timeZone: "Asia/Shanghai",requestID: "shared")
        let book = AccountLedgerContract.text(root,"id")
        let chat = AccountLedgerDialogue(service: service,book: book,owner: store.contextStamp)
        let preview = try await chat.respond("午饭28，地铁4",account: book+"_cash",token: nil)
        XCTAssertTrue(preview.transferable)
        let id = try XCTUnwrap(preview.token)
        do { _ = try await chat.handoff(id); XCTFail("pending outbox") } catch {}
        for row in try store.syncRecords() {
            try store.acknowledge(collection: row.collection,id: row.id,revisionID: row.revisionID)
        }
        let draft = try await chat.handoff(id)
        let review = try draft.review(service,owner: store.contextStamp,book: book)
        XCTAssertTrue(review.text.contains("32.00"))
        XCTAssertEqual(review.ids,["tx_"+id+"_0","tx_"+id+"_1"])
        XCTAssertThrowsError(try draft.review(service,owner: "other",book: book))
        do { _ = try await chat.handoff(id); XCTFail("duplicate handoff") } catch {}
        _ = try? await chat.respond("确认",account: book+"_cash",token: id)
        XCTAssertTrue(try store.list(collection: "finance_transactions",bookID: book).isEmpty)
    }

    func testPrivateReceiptAndRecovery() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder,withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = try AccountLedgerStore(url: folder.appendingPathComponent("private.sqlite"),owner: { "owner" })
        let service = AccountLedgerService(store: store)
        let root = try service.createBook(name: "个人",currency: "CNY",timeZone: "Asia/Shanghai",requestID: "private")
        let book = AccountLedgerContract.text(root,"id")
        let chat = AccountLedgerDialogue(service: service,book: book,owner: store.contextStamp)
        let cash = book+"_cash"
        let first = try await chat.respond("晚餐60",account: cash,token: nil)
        let posted = try await chat.respond("确认",account: cash,token: first.token)
        let repeated = try await chat.respond("确认",account: cash,token: first.token)
        XCTAssertEqual(posted.ids,repeated.ids)
        let share = try await chat.respond("刚才那顿朋友转我30了",account: cash,token: nil)
        let receipt = try await chat.respond("确认",account: cash,token: share.token)
        let offset = try XCTUnwrap(store.get(collection: "finance_transactions",id: XCTUnwrap(receipt.ids.first)))
        XCTAssertEqual(AccountLedgerContract.text(offset,"recoveryKind"),"shared_cost")
        XCTAssertEqual(AccountLedgerContract.text(offset,"originalTransactionId"),posted.ids.first)
        let summary = try await chat.respond("查账",account: cash,token: nil)
        XCTAssertTrue(summary.text.contains("30.00"))
    }

    func testLocalRoutingAndSpokenAmount() throws {
        XCTAssertTrue(PrivateLedgerPrompt.matches("昨晚地铁三块五"))
        XCTAssertFalse(PrivateLedgerPrompt.matches("去年买了个699的耳机，帮我写测评"))
        XCTAssertEqual(try LedgerSpending.parse("地铁三块五",previous: []).first?.amount,"3.5")
        let items = try LedgerSpending.parse("午饭28，地铁4",previous: [])
        XCTAssertEqual(try LedgerSpending.parse("第二笔换成支付宝",previous: items).last?.funding,"支付宝")
    }
    func testRevisionAndRemoval() throws {
        let original = try LedgerSpending.parse("咖啡 16、地铁 4",previous: [])
        let edited = try LedgerSpending.parse("咖啡改为18",previous: original)
        XCTAssertEqual(edited.map(\.amount),["18","4"])
        XCTAssertEqual(try LedgerSpending.parse("地铁先别记",previous: edited),[edited[0]])
        XCTAssertThrowsError(try LedgerSpending.parse("咖啡改为18",previous: original+original))
    }
    func testNoImplicitPayment() {
        for input in ["买了两杯18","帮我算 500 元够不够买耳机","打算买个699的耳机","微信转500到银行卡"] {
            XCTAssertThrowsError(try LedgerSpending.parse(input,previous: []))
        }
    }
}
