import Foundation
import Testing
import ConnorGraphAgent
@testable import ConnorGraphAppSupport

// Source/static checks only on this host; no Swift compilation or test execution.
@Suite("Ordinary category budget")
struct AccountLedgerBudgetTests {
    typealias Record = [String: ConnorJSONValue]
    private func fixture(_ name: String = "budget-v1") throws -> Record {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try JSONDecoder().decode(Record.self,from: Data(contentsOf: root.appendingPathComponent("docs/ledger-fixtures/" + name + ".json")))
    }
    private func object(_ v: Record,_ k: String) throws -> Record { guard case let .object(r)? = v[k] else { throw AccountLedgerError.invalid("fixture object") }; return r }
    private func rows(_ v: Record,_ k: String) -> [Record] { guard case let .array(values)? = v[k] else { return [] }; return values.compactMap { if case let .object(r) = $0 { return r }; return nil } }
    private func snapshot(_ f: Record,plan: Record? = nil,transactions: [Record]? = nil,conflicts: [Record]? = nil) throws -> AccountLedgerBudget.Snapshot {
        try .init(book: object(f,"book"),plan: plan ?? object(f,"expectedBudget"),accounts: rows(f,"accounts"),transactions: transactions ?? rows(f,"transactions"),batches: rows(f,"batches"),sources: rows(f,"sources"),conflicts: conflicts ?? rows(f,"conflicts"))
    }
    @Test func totalBudgetUsesEveryExpenseCategoryAndKeepsUncertainty() throws {
        let f = try fixture("budget-total-v2"); let s = try snapshot(f)
        #expect(try AccountLedgerBudget.build(book: "book",name: "一月总预算",currency: "CNY",category: "",from: "2026-01-01",to: "2026-02-01",limit: "10000",request: AccountLedgerContract.text(f,"requestId")) == s.plan)
        let p = try AccountLedgerBudget.preview(s,offset: 1,limit: 1); #expect(p["usedMinor"] == .string("6600")); #expect(p["remainingMinor"] == .string("3400")); #expect(p["totalContributionCount"] == .number(4)); #expect(rows(p,"rows").count == 1); #expect(try AccountLedgerBudget.preview(s)["rows"] == f["expectedRows"])
        for id in ["cash","travel","missing_remote"] { let changed = try snapshot(f,conflicts: [["collection": .string("finance_accounts"),"id": .string(id),"version": .number(2)]]); #expect(try AccountLedgerBudget.preview(changed)["usedMinor"] == .null) }
        for (key,v) in [("scope",ConnorJSONValue.string("category")),("scope",.null),("categoryId",.string("expense")),("budgetVersion",.number(1))] { var bad = s.plan; bad[key] = v; var rejected = false; do { try AccountLedgerContract.validate(collection: "finance_plans",value: bad) } catch { rejected = true }; #expect(rejected) }
    }
    @Test func goldenAndPagingPreserveFullNetExpense() throws {
        let f = try fixture(); let root = try object(f,"expectedBudget")
        let built = try AccountLedgerBudget.build(book: "book",name: "餐饮预算",currency: "CNY",category: "expense",from: "2026-01-01",to: "2026-02-01",limit: "5000",request: AccountLedgerContract.text(f,"requestId"))
        #expect(built == root)
        let value = try AccountLedgerBudget.preview(snapshot(f))
        #expect(value["usedMinor"] == .string("4500")); #expect(value["remainingMinor"] == .string("500")); #expect(value["usageBasisPoints"] == .string("9000")); #expect(value["rows"] == f["expectedRows"])
        #expect(value["recordedAmountsComplete"] == .bool(false)); #expect(value["pendingTransactionCount"] == .number(1)); #expect(value["postedTransactionCount"] == .number(0))
        let page = try AccountLedgerBudget.preview(snapshot(f),offset: 1,limit: 1)
        #expect(page["usedMinor"] == value["usedMinor"]); #expect(page["totalContributionCount"] == .number(3)); #expect(rows(page,"rows").count == 1)
    }
    @Test func refundDayAndZeroLimitHaveExactSignedMeaning() throws {
        let f = try fixture(); var root = try object(f,"expectedBudget"); root["fromDate"] = .string("2026-01-02")
        let later = try AccountLedgerBudget.preview(snapshot(f,plan: root)); #expect(later["usedMinor"] == .string("-300")); #expect(later["remainingMinor"] == .string("5300")); #expect(later["usageBasisPoints"] == .string("-600"))
        root = try object(f,"expectedBudget"); root["limitMinor"] = .string("0")
        let zero = try AccountLedgerBudget.preview(snapshot(f,plan: root)); #expect(zero["usageBasisPoints"] == .null); #expect(zero["remainingMinor"] == .string("-4500")); #expect(zero["overspentMinor"] == .string("4500"))
    }
    @Test func wideIntegerUsageAndFinalDayStayExact() throws {
        let f = try fixture(); var txs = rows(f,"transactions"); let template = try #require(txs.first)
        for id in ["large_a","large_b"] { var tx = template; tx["id"] = .string(id); tx["revisionId"] = .string(id + "_revision"); tx["kind"] = .string("expense"); tx["businessDate"] = .string("2026-01-20"); tx["entries"] = .array([.object(["accountId": .string("expense"),"amountMinor": .string("9223372036854775807")]),.object(["accountId": .string("cash"),"amountMinor": .string("-9223372036854775807")])]); txs.append(tx) }
        let wide = try AccountLedgerBudget.preview(snapshot(f,transactions: txs)); #expect(wide["usedMinor"] == .string("18446744073709556114")); #expect(wide["usageBasisPoints"] == .string("36893488147419112228"))
        var root = try object(f,"expectedBudget"); root["fromDate"] = .string("9999-12-31"); root["toExclusive"] = .string("10000-01-01"); var last = template; last["businessDate"] = .string("9999-12-31")
        let end = try AccountLedgerBudget.preview(snapshot(f,plan: root,transactions: [last],conflicts: [])); #expect(end["usedMinor"] == .string("3800")); #expect(end["recordedAmountsComplete"] == .bool(true))
    }
    @Test func metadataDisputesDoNotProduceFalseZeroAndCreationCannotChange() throws {
        let f = try fixture(); let root = try object(f,"expectedBudget")
        let blocked = try AccountLedgerBudget.preview(snapshot(f,conflicts: [["collection": .string("finance_plans"),"id": root["id"] ?? .null,"version": .number(3)]]))
        #expect(blocked["calculationAvailable"] == .bool(false)); #expect(blocked["usedMinor"] == .null); #expect(rows(blocked,"rows").isEmpty)
        for field in ["budgetVersion","archived","limitMinor","name"] { var bad = root; bad[field] = .null; #expect(throws: (any Error).self) { try AccountLedgerBudget.validate(collection: "finance_plans",value: bad) } }
        var changed = root; changed["creationKey"] = .string(AccountLedgerContract.text(root,"creationKey") + "a")
        #expect(throws: (any Error).self) { try AccountLedgerBudget.checkWrite(collection: "finance_plans",value: changed,old: root) }
    }
    @Test func serviceLifecycleKeepsOriginalReceiptsAfterDeletionWithoutPostingMoney() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("budget-service-" + UUID().uuidString); defer { try? FileManager.default.removeItem(at: directory) }; let store = try AccountLedgerStore(url: directory.appendingPathComponent("a.sqlite"),owner: { "alice" }); let s = AccountLedgerService(store: store); let f = try fixture()
        for (collection,values) in [("finance_books",[try object(f,"book")]),("finance_accounts",rows(f,"accounts")),("finance_transactions",rows(f,"transactions"))] { for value in values { _ = try store.applyRemote(collection: collection,id: AccountLedgerContract.text(value,"id"),value: value,deleted: false,version: 1) } }
        let money = try store.list(collection: "finance_transactions",bookID: "book")
        let root = try s.createBudget(bookID: "book",name: "餐饮预算",currency: "CNY",categoryID: "expense",from: "2026-01-01",toExclusive: "2026-02-01",limitMinor: "5000",requestID: "budget-food-january"); let id = AccountLedgerContract.text(root,"id"); let revision = AccountLedgerContract.text(root,"revisionId")
        let edit = try s.updateBudget(bookID: "book",id: id,name: "餐饮调整",categoryID: "expense",from: "2026-01-01",toExclusive: "2026-02-01",limitMinor: "6000",expectedRevisionID: revision,requestID: "adjust-budget")
        #expect(throws: (any Error).self) { try s.updateBudget(bookID: "book",id: id,name: "过期",categoryID: "expense",from: "2026-01-01",toExclusive: "2026-02-01",limitMinor: "6000",expectedRevisionID: revision,requestID: "stale-budget") }
        let archive = try s.setBudgetArchived(bookID: "book",id: id,archived: true,expectedRevisionID: AccountLedgerContract.text(edit,"revisionId"),requestID: "archive-budget")
        #expect(try s.budgets(bookID: "book")["totalCount"] == .number(0)); #expect(try s.budgets(bookID: "book",includeArchived: true)["totalCount"] == .number(1)); #expect(try s.budgetPreview(bookID: "book",id: id)["calculationAvailable"] == .bool(true))
        var deleted = archive; deleted["parentRevisionId"] = archive["revisionId"]; deleted["revisionId"] = .string("delete_budget_service"); try store.save(collection: "finance_plans",value: deleted,requestID: "delete-budget",deleted: true)
        #expect(try s.createBudget(bookID: "book",name: "餐饮预算",currency: "CNY",categoryID: "expense",from: "2026-01-01",toExclusive: "2026-02-01",limitMinor: "5000",requestID: "budget-food-january") == root)
        #expect(try s.updateBudget(bookID: "book",id: id,name: "餐饮调整",categoryID: "expense",from: "2026-01-01",toExclusive: "2026-02-01",limitMinor: "6000",expectedRevisionID: revision,requestID: "adjust-budget") == edit)
        #expect(try store.get(collection: "finance_plans",id: id) == nil); #expect(try store.list(collection: "finance_transactions",bookID: "book") == money)
    }

    @Test func totalBudgetServiceKeepsScopeAndOrdinaryTransactions() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("total-budget-" + UUID().uuidString); defer { try? FileManager.default.removeItem(at: directory) }; let store = try AccountLedgerStore(url: directory.appendingPathComponent("a.sqlite"),owner: { "alice" }); let s = AccountLedgerService(store: store); let f = try fixture("budget-total-v2")
        for (collection,values) in [("finance_books",[try object(f,"book")]),("finance_accounts",rows(f,"accounts")),("finance_transactions",rows(f,"transactions"))] { for value in values { _ = try store.applyRemote(collection: collection,id: AccountLedgerContract.text(value,"id"),value: value,deleted: false,version: 1) } }
        let money = try store.list(collection: "finance_transactions",bookID: "book"); let root = try s.createBudget(bookID: "book",name: "一月总预算",currency: "CNY",categoryID: "",from: "2026-01-01",toExclusive: "2026-02-01",limitMinor: "10000",requestID: "budget-total-january"); let id = AccountLedgerContract.text(root,"id"); #expect(try s.budgetPreview(bookID: "book",id: id)["usedMinor"] == .string("7200")) // No actual conflict was seeded in this Store fixture.
        #expect(throws: (any Error).self) { try s.updateBudget(bookID: "book",id: id,name: "改成分类",categoryID: "expense",from: "2026-01-01",toExclusive: "2026-02-01",limitMinor: "10000",expectedRevisionID: AccountLedgerContract.text(root,"revisionId"),requestID: "total-scope-change") }
        #expect(throws: (any Error).self) { try s.createBudget(bookID: "book",name: "错误币种",currency: "USD",categoryID: "",from: "2026-01-01",toExclusive: "2026-02-01",limitMinor: "1",requestID: "total-wrong-currency") }
        let archived = try s.setBudgetArchived(bookID: "book",id: id,archived: true,expectedRevisionID: AccountLedgerContract.text(root,"revisionId"),requestID: "total-archive"); _ = try s.setBudgetArchived(bookID: "book",id: id,archived: false,expectedRevisionID: AccountLedgerContract.text(archived,"revisionId"),requestID: "total-restore"); let current = try #require(store.get(collection: "finance_plans",id: id)); var remote = current; remote.removeValue(forKey: "scope"); remote["budgetVersion"] = .number(1); remote["categoryId"] = .string("expense"); remote["parentRevisionId"] = current["revisionId"]; remote["revisionId"] = .string("remote_category_budget_scope"); _ = try store.applyRemote(collection: "finance_plans",id: id,value: remote,deleted: false,version: 9); #expect(throws: (any Error).self) { try store.resolve(collection: "finance_plans",id: id,expectedVersion: 9,keepLocal: true,requestID: "budget-keep-local-scope") }; #expect(try store.get(collection: "finance_plans",id: id) == current); try store.resolve(collection: "finance_plans",id: id,expectedVersion: 9,keepLocal: false,requestID: "budget-adopt-remote-scope"); #expect(try store.get(collection: "finance_plans",id: id) == remote); #expect(try store.list(collection: "finance_transactions",bookID: "book") == money)
    }

    @Test func ordinaryChatBudgetActionsUseCapturedContextAndDoNotPostMoney() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("budget-chat-" + UUID().uuidString); defer { try? FileManager.default.removeItem(at: directory) }; let store = try AccountLedgerStore(url: directory.appendingPathComponent("a.sqlite"),owner: { "alice" }); let s = AccountLedgerService(store: store); let f = try fixture()
        for (collection,values) in [("finance_books",[try object(f,"book")]),("finance_accounts",rows(f,"accounts")),("finance_transactions",rows(f,"transactions"))] { for value in values { _ = try store.applyRemote(collection: collection,id: AccountLedgerContract.text(value,"id"),value: value,deleted: false,version: 1) } }
        let money = try store.list(collection: "finance_transactions",bookID: "book"); let writer = AccountLedgerWriteTool(service: s); let query = AccountLedgerQueryTool(service: s); let registry = AgentToolRegistry(tools: [query,writer]); var captured = AgentToolExecutionContext(runID: "run",sessionID: "session",groupID: "default",userPrompt: "建立餐饮预算",toolCallID: "budget-call",policyEngine: AgentPolicyEngine(permissionMode: .allowAll)); captured.runScopes = registry.captureRunScopes(); let context = captured
        let input: Record = ["action": .string("create_budget"),"bookId": .string("book"),"name": .string("会话预算"),"currency": .string("CNY"),"categoryId": .string("expense"),"from": .string("2026-01-01"),"toExclusive": .string("2026-02-01"),"limitMinor": .string("5000"),"requestId": .string("chat-budget")]; let raw = String(decoding: try JSONEncoder().encode(input),as: UTF8.self)
        let response = try await writer.execute(arguments: AgentToolArguments(json: raw),context: context); let saved = try JSONDecoder().decode(Record.self,from: Data(response.contentText.utf8)); let root = try object(saved,"result"); #expect(root["kind"] == .string("budget")); let retry = try await writer.execute(arguments: AgentToolArguments(json: raw),context: context); #expect(try JSONDecoder().decode(Record.self,from: Data(retry.contentText.utf8)) == saved)
        let read: Record = ["action": .string("budget_preview"),"bookId": .string("book"),"id": root["id"] ?? .null,"limit": .number(1)]; let readRaw = String(decoding: try JSONEncoder().encode(read),as: UTF8.self); let result = try await query.execute(arguments: AgentToolArguments(json: readRaw),context: context); let preview = try JSONDecoder().decode(Record.self,from: Data(result.contentText.utf8)); #expect(preview["calculationAvailable"] == .bool(true)); #expect(rows(preview,"rows").count == 1)
        var total = input; total["categoryId"] = .string(""); total["requestId"] = .string("chat-total-budget"); let totalRaw = String(decoding: try JSONEncoder().encode(total),as: UTF8.self); let responseTotal = try await writer.execute(arguments: AgentToolArguments(json: totalRaw),context: context); let totalReceipt = try JSONDecoder().decode(Record.self,from: Data(responseTotal.contentText.utf8)); #expect(try object(totalReceipt,"result")["scope"] == .string("total"))
        for v in [ConnorJSONValue.null,.number(5)] { var bad = total; bad["categoryId"] = v; let badRaw = String(decoding: try JSONEncoder().encode(bad),as: UTF8.self); await #expect(throws: (any Error).self) { try await writer.execute(arguments: AgentToolArguments(json: badRaw),context: context) } }; total.removeValue(forKey: "categoryId"); let missingRaw = String(decoding: try JSONEncoder().encode(total),as: UTF8.self); await #expect(throws: (any Error).self) { try await writer.execute(arguments: AgentToolArguments(json: missingRaw),context: context) }
        var invalid = captured; invalid.runScopes = [:]; let expired = invalid; await #expect(throws: (any Error).self) { try await writer.execute(arguments: AgentToolArguments(json: raw),context: expired) }; await #expect(throws: (any Error).self) { try await query.execute(arguments: AgentToolArguments(json: readRaw),context: expired) }; #expect(try store.list(collection: "finance_transactions",bookID: "book") == money)
    }

}
