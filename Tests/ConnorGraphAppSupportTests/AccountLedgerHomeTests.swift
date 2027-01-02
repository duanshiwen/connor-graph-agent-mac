import Foundation
import ConnorGraphAgent
import Testing
@testable import ConnorGraphAppSupport

@Suite("财务首页自动记账")
struct AccountLedgerHomeTests {
    @Test func modelExpenseValidation() throws {

        let json = #"[{"date":"2027-01-02","label":"晚饭","category":"餐饮","amount":19.6,"payment":"微信亲情卡"}]"#
        let items = try LedgerExpenseSuggestion.decode(json, currency: "CNY")
        #expect(items.first?.category == "餐饮")
        #expect(items.first?.amount == "19.6")
        #expect(items.first?.payment == "微信亲情卡")
        #expect(throws: AccountLedgerError.self) {
            try LedgerExpenseSuggestion.decode(json, currency: "JPY")
        }
    }

    @Test @MainActor func ignoreLegacyLinesAndRecognizeNewInput() async throws {
        let legacy = #"{"lines":[{"label":"打车","amount":"35"}],"input":"旧输入","reviewing":true,"receipt":[],"questions":[],"masked":false}"#
        let session = LedgerHomeSession()
        session.restore(try JSONDecoder().decode(HomeLocalState.self, from: Data(legacy.utf8)))
        #expect(session.input.isEmpty)
        let saved = String(decoding: try JSONEncoder().encode(session.snapshot), as: UTF8.self)
        #expect(!saved.contains("lines") && !saved.contains("旧输入"))
        let provider = AnyAgentModelProvider(modelID:"fake", complete:{ request in
            #expect(request.messages.count == 2)
            switch request.messages.last?.content {
            case "晚饭19.6元。微信亲情卡支付。":
                return AgentModelResponse(text: #"[{"date":"2027-01-02","label":"晚饭","amount":"19.6","category":"餐饮","payment":"微信亲情卡"}]"#)
            case "咖啡十六块":
                return AgentModelResponse(text: #"[{"date":"2027-01-02","label":"咖啡","amount":"16","category":"餐饮"}]"#)
            default:
                return AgentModelResponse(text: #"{"action":"analysis"}"#)
            }
        })
        for input in ["晚饭19.6元。微信亲情卡支付。","咖啡十六块"] {
            session.input = input
            let intent = try await ExpenseIntent.recognize(provider:provider,input:session.input,currency:"CNY",categoryNames:[])
            guard case .expense(let items) = intent else { Issue.record("未识别支出"); return }
            #expect(items.count == 1)
            #expect(items.first?.category == "餐饮")
        }
        let query = try await ExpenseIntent.recognize(provider:provider,input:"本月花了多少",currency:"CNY",categoryNames:[])
        guard case .command(let command) = query else { Issue.record("查询误记账"); return }
        #expect(command.action == .analysis)
    }

    @Test func followUpWithoutAmount() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:url) }
        let store = try AccountLedgerStore(url:url,owner:{"local"},context:{"session"})
        let service = AccountLedgerService(store:store)
        let (book,rows) = try LedgerHomeWrite.apply(service:service,stamp:"session",current:"",date:"2027-01-02",
            request:"dinner",tz:"Asia/Shanghai",unit:"CNY",lines:[HomeLine(businessDate:"2027-01-02",label:"晚饭",amount:"19.60")])
        let provider = AnyAgentModelProvider(modelID:"fake", complete:{ request in
            #expect(request.messages.first?.content.contains("19.60") == true)
            #expect(request.messages.last?.content == "今天晚饭是用微信支付。")
            return AgentModelResponse(text: #"{"action":"update","index":0,"note":"晚饭 · 微信支付"}"#)
        })
        let result = try await ExpenseIntent.recognize(provider:provider,input:"今天晚饭是用微信支付。",
            currency:"CNY",categoryNames:[],recent:rows,today:"2027-01-02")
        guard case .command(let command) = result else { Issue.record("补充信息误记账"); return }
        func update() throws -> HomeRow {
            try LedgerHomeWrite.update(service:service,stamp:"session",book:book,command:command,recent:rows,funding:[]).0
        }
        let updated = try update()
        #expect(updated["id"] == rows.first?["id"])
        #expect(updated["entries"] == rows.first?["entries"])
        #expect(ledgerHomeField(updated,"note") == "晚饭 · 微信支付")
        #expect(try store.list(collection:"finance_transactions",bookID:book).count == 1)
        #expect(throws: AccountLedgerError.self) { try update() }
    }

    @Test func backdatedExpensesAcrossYears() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:url) }
        let store = try AccountLedgerStore(url:url,owner:{"local"},context:{"session"})
        let service = AccountLedgerService(store:store)
        let provider = AnyAgentModelProvider(modelID:"fake", complete:{ request in
            #expect(request.messages.first?.content.contains("今天：2027-01-02") == true)
            #expect(request.messages.first?.content.contains("只有今天") == false)
            #expect(request.messages.last?.content == "昨天买了两杯奶茶，花了23块钱。前天打车18元。")
            return AgentModelResponse(text: #"[{"date":"2027-01-01","label":"两杯奶茶","amount":"23","category":"餐饮"},{"date":"2026-12-31","label":"打车","amount":"18","category":"交通"}]"#)
        })
        let intent = try await ExpenseIntent.recognize(provider:provider,input:"昨天买了两杯奶茶，花了23块钱。前天打车18元。",
            currency:"CNY",categoryNames:[],today:"2027-01-02")
        guard case .expense(let items) = intent else { Issue.record("未识别补记"); return }
        let lines = items.map { HomeLine(businessDate:$0.businessDate,label:$0.label,amount:$0.amount,suggestedCategory:$0.category) }
        func post(_ batch:[HomeLine]) throws -> (String,[HomeRow]) {
            try LedgerHomeWrite.apply(service:service,stamp:"session",current:"",date:"2027-01-02",
                request:"history",tz:"Asia/Shanghai",unit:"CNY",lines:batch)
        }
        for invalid in ["2027-01-03","2026-02-29"] {
            #expect(throws:AccountLedgerError.self) { try post(lines + [HomeLine(businessDate:invalid,label:"饭",amount:"1")]) }
        }
        let (book,rows) = try post(lines)
        #expect(rows.map { ledgerHomeField($0,"businessDate") } == ["2027-01-01","2026-12-31"])
        #expect(try post(lines).1 == rows)
        let dec = try service.summary(bookID:book,from:"2026-12-01",toExclusive:"2027-01-01")
        let jan = try service.summary(bookID:book,from:"2027-01-01",toExclusive:"2027-02-01")
        #expect(ledgerHomeField(dec,"expenseMinor") == "1800")
        #expect(ledgerHomeField(jan,"expenseMinor") == "2300")
    }

    @Test func postRetryAndUndo() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:url) }
        let store = try AccountLedgerStore(url:url,owner:{"local"},context:{"session"})
        let service = AccountLedgerService(store:store)
        let lines = [HomeLine(businessDate:"2026-06-15",label:"晚饭",amount:"68",suggestedCategory:"餐饮"), HomeLine(businessDate:"2026-06-15",label:"打车",amount:"30")]
        func post() throws -> (String,[HomeRow]) {
            try LedgerHomeWrite.apply(service:service,stamp:"session",current:"",date:"2026-06-15",
                request:"first",tz:"Asia/Shanghai",unit:"CNY",lines:lines)
        }
        let before = try store.list(collection:"finance_books")
        #expect(before.isEmpty)
        let (book,receipt) = try post()
        let (_,again) = try post()
        #expect(again == receipt)
        let categories = try store.list(collection:"finance_accounts",bookID:book).filter { ledgerHomeField($0,"name") == "餐饮" }
        #expect(categories.count == 1)
        #expect(ledgerHomeEntries(receipt.first ?? [:]).contains { ledgerHomeField($0,"accountId") == ledgerHomeField(categories.first,"id") })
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
