import Foundation
import Testing
@testable import ConnorGraphAppSupport

@Suite("财务首页整批确认")
struct AccountLedgerHomeTests {
    @Test func sendNaturalExpense() {
        #expect(ledgerHomeMessage("帮我记一笔：今天晚饭花了68元，打车 35 块。") == "晚饭68元，打车 35元")
        let items = ledgerHomeItems(ledgerHomeMessage("帮我记一笔：今天晚饭花了68元，打车 35 块。")) ?? []
        #expect(items.map(\.label) == ["晚饭","打车"])
        #expect(items.map(\.amount) == ["68","35"])
        #expect(ledgerHomeCorrection("打车改成 30",labels:items.map(\.label))?.index == 1)
        #expect(ledgerHomeCorrection("打车改成 30",labels:["打车","打车"]) == nil)
        #expect(ledgerHomeItems("晚饭68，打车") == nil)
        #expect(ledgerHomeMessage("打车改成30。") == "打车改成30")
        #expect(ledgerHomeMessage("昨天收到退款32元") == "昨天收到退款32元")
    }

    @Test func previewRetryAndUndo() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:url) }
        let store = try AccountLedgerStore(url:url,owner:{"local"},context:{"session"})
        let service = AccountLedgerService(store:store)
        let lines = [HomeLine(label:"晚饭",amount:"68"), HomeLine(label:"打车",amount:"30")]
        func post() throws -> (String,[HomeRow]) {
            try LedgerHomeWrite.apply(service:service,stamp:"session",current:"",date:"2026-06-15",
                request:"first",tz:"Asia/Shanghai",unit:"CNY",lines:lines)
        }
        let before = try store.list(collection:"finance_books")
        #expect(before.isEmpty)
        let (book,receipt) = try post()
        let (_,again) = try post()
        #expect(again == receipt)
        #expect(throws: Error.self) {
            _ = try LedgerHomeWrite.apply(service:service,stamp:"session",current:"",date:"2026-06-15",
                request:"first",tz:"Asia/Shanghai",unit:"CNY",lines:[lines[0]])
        }
        #expect(receipt.count == 2)
        func expense() throws -> String {
            let summary = try service.summary(bookID:book,from:"2026-06-01",toExclusive:"2026-07-01")
            return ledgerHomeField(summary,"expenseMinor")
        }
        func undo(_ rows:[HomeRow]) throws {
            _ = try LedgerHomeWrite.apply(service:service,stamp:"session",current:book,date:"2026-06-15",
                request:"undo",tz:"Asia/Shanghai",unit:"CNY",lines:[],prior:rows,undo:true)
        }
        var stale = receipt
        stale[1]["revisionId"] = .string("changed")
        #expect(throws: AccountLedgerError.self) { try undo(stale) }
        #expect(try expense() == "9800")
        try undo(receipt)
        #expect(try expense() == "0")
    }
}
