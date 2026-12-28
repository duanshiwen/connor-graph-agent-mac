import Foundation
import SwiftUI

enum BudgetUI {
    typealias Record = [String: ConnorJSONValue]
    #if os(macOS)
    static let height: CGFloat = 40
    #else
    static let height: CGFloat = 48
    #endif
    static func text(_ r: Record?,_ k: String) -> String { AccountLedgerContract.text(r ?? [:],k) }
    static func object(_ r: Record,_ k: String) -> Record? { if case let .object(v)? = r[k] { return v }; return nil }
    static func rows(_ r: Record,_ k: String = "rows") -> [Record] { AccountLedgerReviewUI.rows(r,k) }
    static func integer(_ r: Record,_ k: String) -> Int { AccountLedgerImportDraft.integer(r,k) ?? 0 }
    static func money(_ value: String,_ currency: String) -> String { let negative = value.hasPrefix("-"); let raw = negative ? String(value.dropFirst()) : value; if currency == "JPY" { return value }; let padded = String(repeating: "0",count: max(0,3 - raw.utf8.count)) + raw; return (negative ? "−" : "") + String(padded.dropLast(2)) + "." + String(padded.suffix(2)) }
    static func amount(_ r: Record,_ k: String,_ currency: String) -> String { guard case let .string(v)? = r[k] else { return "暂不可计算" }; return money(v,currency) + " " + currency }
    static func reason(_ code: String) -> String { switch code { case "book_conflict": return "账本有版本争议"; case "budget_conflict": return "预算有版本争议"; case "category_conflict": return "分类有版本争议"; case "currency_mismatch": return "预算与账本币种不同"; case "category_unavailable": return "原支出分类尚未到达或类型不符"; default: return CarryUI.reason(code) } }
}

@MainActor struct AccountLedgerBudgetListView: View {
    @Bindable var model: AccountLedgerFeatureModel
    private let owner: String
    private let book: String
    @State private var snapshot: BudgetUI.Record = [:]
    @State private var failure: String?
    @State private var generation = 0
    init(model: AccountLedgerFeatureModel) { self.model = model; owner = model.runtime.contextStamp; book = model.selectedBookID ?? "" }
    private var current: Bool { model.runtime.contextStamp == owner && model.selectedBookID == book && model.listSection == "预算" }
    var body: some View {
        VStack(alignment: .leading,spacing: 12) {
            Button { model.selectedBudgetID = nil; model.selectedBudgetContribution = nil; model.form = "budget-new"; model.detailActive = true } label: { Text("新建预算").frame(maxWidth: .infinity,minHeight: BudgetUI.height,alignment: .leading) }
            Button { model.includeArchivedBudgets.toggle(); model.budgetListOffset = 0 } label: { Text(model.includeArchivedBudgets ? "只看使用中的预算" : "包括已归档预算").frame(maxWidth: .infinity,minHeight: BudgetUI.height,alignment: .leading) }
            Text("预算只规划额度，不自动付款或生成流水。")
            ForEach(Array(BudgetUI.rows(snapshot).enumerated()),id: \.offset) { _,root in
                Button { model.showBudget(BudgetUI.text(root,"id")) } label: { Text(BudgetUI.text(root,"name") + (root["archived"] == .bool(true) ? " · 已归档" : "") + "\n" + BudgetUI.text(root,"fromDate") + " 至 " + BudgetUI.text(root,"toExclusive") + "（不含）").frame(maxWidth: .infinity,minHeight: BudgetUI.height,alignment: .leading) }
            }
            if snapshot["totalCount"] == .number(0) { Text("还没有预算，先为全部支出或一个分类定个额度吧。") }
            if model.budgetListOffset > 0 { Button { model.budgetListOffset = max(0,model.budgetListOffset - 30) } label: { Text("上一页预算").frame(minHeight: BudgetUI.height) } }
            if snapshot["hasMore"] == .bool(true) { Button { model.budgetListOffset += 30 } label: { Text("下一页预算").frame(minHeight: BudgetUI.height) } }
            AccountLedgerCarryListView(model: model).id(owner + "|" + book)
            AccountLedgerAlertListView(model: model).id(owner + "|" + book)
            if let failure { Text(failure).foregroundStyle(.red) }
        }.font(.system(size: 14)).task(id: "\(model.dataRevision)|\(model.budgetListOffset)|\(model.includeArchivedBudgets)") { await load() }.onDisappear { generation &+= 1 }
    }
    private func load() async { generation &+= 1; let expected = generation; let service = model.runtime.service; let owner = owner; let book = book; let offset = model.budgetListOffset; let include = model.includeArchivedBudgets
        do { let value = try await Task.detached { try service.store.inContext(expected: owner) { try service.budgets(bookID: book,includeArchived: include,offset: offset,limit: 30) } }.value; guard !Task.isCancelled, current, generation == expected else { return }; snapshot = value; failure = nil } catch { if current, generation == expected { failure = error.localizedDescription } }
    }
}

@MainActor struct AccountLedgerBudgetDetailView: View {
    @Bindable var model: AccountLedgerFeatureModel
    let id: String
    private let owner: String
    private let book: String
    @State private var snapshot: BudgetUI.Record = [:]
    @State private var offset = 0
    @State private var generation = 0
    @State private var failure: String?
    @State private var pendingArchive = false
    @State private var posting = false
    @State private var request = UUID().uuidString
    @State private var requestRevision = ""
    init(model: AccountLedgerFeatureModel,id: String) { self.model = model; self.id = id; owner = model.runtime.contextStamp; book = model.selectedBookID ?? "" }
    private var current: Bool { model.runtime.contextStamp == owner && model.selectedBookID == book && model.selectedBudgetID == id && model.section == "预算" && model.detailActive && model.form.isEmpty }
    private var root: BudgetUI.Record { BudgetUI.object(snapshot,"plan") ?? [:] }
    private var currency: String { BudgetUI.text(root,"currency") }
    var body: some View {
        VStack(alignment: .leading,spacing: 12) {
            if let row = model.selectedBudgetContribution {
                Button { model.selectedBudgetContribution = nil } label: { Text("← 返回预算").frame(minHeight: BudgetUI.height) }
                AccountLedgerBudgetContribution(model: model,row: row,budget: id).id(owner + "|" + book + "|" + BudgetUI.text(row,"transactionId"))
            } else {
                Button { model.back() } label: { Text("← 返回预算列表").frame(minHeight: BudgetUI.height) }
                Text(BudgetUI.text(root,"name") + (root["archived"] == .bool(true) ? " · 已归档" : "")).font(.title2)
                Text(BudgetUI.text(root,"scope") == "total" ? "范围：总预算（全部支出分类）" : "范围：分类 · " + BudgetUI.text(BudgetUI.object(snapshot,"category"),"name")); Text(BudgetUI.text(root,"fromDate") + " 至 " + BudgetUI.text(root,"toExclusive") + "（不含）；结转须明确设置。")
                Text("基础额度：" + BudgetUI.amount(snapshot,"baseLimitMinor",currency)); Text("结转额度：" + BudgetUI.amount(snapshot,"carryInMinor",currency)); Text("有效额度：" + BudgetUI.amount(snapshot,"limitMinor",currency)); Text("已纳入净费用：" + BudgetUI.amount(snapshot,"usedMinor",currency)); Text("剩余额度：" + BudgetUI.amount(snapshot,"remainingMinor",currency)); Text("超出额度：" + BudgetUI.amount(snapshot,"overspentMinor",currency))
                Text(snapshot["usageBasisPoints"] == .null || snapshot["usageBasisPoints"] == nil ? "使用率：零额度或暂不可计算" : "使用率：" + BudgetUI.money(BudgetUI.text(snapshot,"usageBasisPoints"),"CNY") + "%")
                Text(snapshot["recordedAmountsComplete"] == .bool(true) ? "当前接收流水已纳入；这不表示已导入全部外部账单。" : "当前账本有 \(BudgetUI.integer(snapshot,"pendingTransactionCount")) 条待资料或版本核对；以上只含已纳入部分。")
                if case let .array(reasons)? = snapshot["blockingReasons"] { ForEach(reasons.indices,id: \.self) { index in if case let .string(code) = reasons[index] { Text(BudgetUI.reason(code)) } } }
                Button { model.form = "budget-alert" } label: { Text("阈值提醒设置与历史").frame(minHeight: BudgetUI.height) }.disabled(posting)
                Button { model.form = "budget-carry" } label: { Text("结转设置、停用与历史").frame(minHeight: BudgetUI.height) }.disabled(posting)
                if !root.isEmpty {
                    if root["archived"] != .bool(true) { Button { model.form = "budget-edit" } label: { Text("调整预算").frame(minHeight: BudgetUI.height) }.disabled(posting) }
                    Button { pendingArchive = true } label: { Text(root["archived"] == .bool(true) ? "恢复预算" : "归档预算").frame(minHeight: BudgetUI.height) }.disabled(posting)
                }
                Text("贡献流水 · 共 \(BudgetUI.integer(snapshot,"totalContributionCount")) 条").font(.headline); Text("退款按到账业务日冲减；更正、撤销及完整整批撤回会更新这里。")
                ForEach(Array(BudgetUI.rows(snapshot).enumerated()),id: \.offset) { _,row in Button { model.selectedBudgetContribution = row } label: { Text(BudgetUI.text(row,"businessDate") + " · " + BudgetUI.text(row,"note") + " · " + BudgetUI.amount(row,"netExpenseMinor",currency)).frame(maxWidth: .infinity,minHeight: BudgetUI.height,alignment: .leading) } }
                if offset > 0 { Button { Task { await load(max(0,offset - 20)) } } label: { Text("上一页流水").frame(minHeight: BudgetUI.height) }.disabled(posting) }
                if snapshot["hasMore"] == .bool(true) { Button { Task { await load(offset + 20) } } label: { Text("下一页流水").frame(minHeight: BudgetUI.height) }.disabled(posting) }
                Button { Task { await load(offset) } } label: { Text("重新读取预算").frame(minHeight: BudgetUI.height) }.disabled(posting)
            }
            if let failure { Text(failure).foregroundStyle(.red) }
        }.font(.system(size: 14)).task(id: model.dataRevision) { await load(offset) }.onDisappear { generation &+= 1; pendingArchive = false }
        .confirmationDialog(root["archived"] == .bool(true) ? "恢复预算？" : "归档预算？",isPresented: $pendingArchive) { Button("确认") { Task { await archive() } }; Button("返回",role: .cancel) {} } message: { Text("保留预算历史与全部流水，不改变资金金额。") }
    }
    private func load(_ next: Int) async { guard current, !posting else { return }; generation &+= 1; let expected = generation; let service = model.runtime.service; let owner = owner; let book = book; let id = id
        do { let value = try await Task.detached { try service.store.inContext(expected: owner) { try service.budgetPreview(bookID: book,id: id,offset: next,limit: 20) } }.value; guard !Task.isCancelled, current, generation == expected else { return }; let revision = BudgetUI.text(BudgetUI.object(value,"plan"),"revisionId"); if revision != requestRevision { request = UUID().uuidString; requestRevision = revision }; snapshot = value; offset = next; failure = nil } catch { if current, generation == expected { snapshot = [:]; failure = error.localizedDescription } }
    }
    private func archive() async { guard current, !posting, !root.isEmpty else { return }; let service = model.runtime.service; let owner = owner; let book = book; let id = id; let expected = generation; let revision = BudgetUI.text(root,"revisionId"); let archived = root["archived"] != .bool(true); let stable = request; posting = true
        do { _ = try await Task.detached { try service.store.inContext(expected: owner) { try service.setBudgetArchived(bookID: book,id: id,archived: archived,expectedRevisionID: revision,requestID: stable) } }.value; guard !Task.isCancelled, current, generation == expected else { posting = false; return }; posting = false; model.reload(); await load(offset) } catch { posting = false; if current, generation == expected { failure = error.localizedDescription } }
    }
}

@MainActor private struct AccountLedgerBudgetContribution: View {
    @Bindable var model: AccountLedgerFeatureModel
    let row: BudgetUI.Record
    let budget: String
    @State private var transaction: BudgetUI.Record?
    @State private var failure: String?
    var body: some View {
        VStack(alignment: .leading,spacing: 12) {
            Text("预算贡献来源").font(.title2); Text(BudgetUI.text(row,"businessDate") + " · " + BudgetUI.text(row,"note")); Text("当次净费用：" + BudgetUI.amount(row,"netExpenseMinor",model.currency)); Text("流水：" + BudgetUI.text(row,"transactionId") + "\n预览版本：" + BudgetUI.text(row,"revisionId")).textSelection(.enabled)
            if let transaction { if transaction["revisionId"] != row["revisionId"] { Text("流水版本已变化；当前金额以重新读取预算为准。") }; Text("当前流水：" + BudgetUI.text(transaction,"kind") + " · " + BudgetUI.text(transaction,"businessDate")); ForEach(Array(BudgetUI.rows(transaction,"entries").enumerated()),id: \.offset) { _,entry in Text(BudgetUI.text(entry,"accountId") + " · " + BudgetUI.amount(entry,"amountMinor",model.currency)) } } else { Text("当前来源未到达或已删除，请返回预算重新读取。") }
            if let failure { Text(failure).foregroundStyle(.red) }
        }.task { let owner = model.runtime.contextStamp; let book = model.selectedBookID ?? ""; let service = model.runtime.service; let id = BudgetUI.text(row,"transactionId"); do { let value = try await Task.detached { try service.store.inContext(expected: owner) { try service.store.get(collection: "finance_transactions",id: id) } }.value; guard !Task.isCancelled, model.runtime.contextStamp == owner, model.selectedBookID == book, model.selectedBudgetID == budget, BudgetUI.text(value,"bookId") == book else { return }; transaction = value } catch { failure = error.localizedDescription } }
    }
}

@MainActor struct AccountLedgerBudgetForm: View {
    @Bindable var model: AccountLedgerFeatureModel
    private let owner: String
    private let book: String
    private let id: String?
    private let form: String
    @State private var root: BudgetUI.Record?
    @State private var accounts: [BudgetUI.Record] = []
    @State private var name = ""
    @State private var category = ""
    @State private var from = ""
    @State private var to = ""
    @State private var ceiling = "0"
    @State private var currency = ""
    @State private var loaded = false
    @State private var posting = false
    @State private var failure: String?
    @State private var request = UUID().uuidString
    init(model: AccountLedgerFeatureModel) { self.model = model; owner = model.runtime.contextStamp; book = model.selectedBookID ?? ""; id = model.selectedBudgetID; form = model.form }
    private var current: Bool { model.runtime.contextStamp == owner && model.selectedBookID == book && model.selectedBudgetID == id && model.form == form && model.section == "预算" && model.detailActive }
    var body: some View {
        VStack(alignment: .leading,spacing: 12) {
            Button { model.back() } label: { Text("← 返回预算").frame(minHeight: BudgetUI.height) }.disabled(posting); Text(id == nil ? "新建预算" : "调整预算").font(.title2); Text("保存在普通账本资料中，不生成资金流水。")
            if loaded { TextField("预算名称",text: $name).frame(minHeight: BudgetUI.height).textFieldStyle(.roundedBorder); Picker("预算范围",selection: $category) { if id == nil || BudgetUI.text(root,"scope") == "total" { Text("总预算（全部支出分类）").tag("") }; if BudgetUI.text(root,"scope") != "total" { ForEach(Array(accounts.enumerated()),id: \.offset) { _,a in Text(BudgetUI.text(a,"name")).tag(BudgetUI.text(a,"id")) } } }.frame(minHeight: BudgetUI.height); TextField("含起日 yyyy-MM-dd",text: $from).frame(minHeight: BudgetUI.height).textFieldStyle(.roundedBorder); TextField("不含止日 yyyy-MM-dd",text: $to).frame(minHeight: BudgetUI.height).textFieldStyle(.roundedBorder); TextField("额度（\(currency)，可填0）",text: $ceiling).frame(minHeight: BudgetUI.height).textFieldStyle(.roundedBorder); Button { Task { await save() } } label: { Text(posting ? "保存中…" : "保存预算").frame(minHeight: BudgetUI.height) }.disabled(posting) } else { Text("正在读取分类…") }
            if let failure { Text(failure).foregroundStyle(.red) }
        }.font(.system(size: 14)).disabled(posting).task { await load() }
    }
    private func load() async { let service = model.runtime.service; let owner = owner; let book = book; let id = id
        do { let data = try await Task.detached { try service.store.inContext(expected: owner) { try service.store.transaction { () -> (BudgetUI.Record,[BudgetUI.Record],BudgetUI.Record?) in guard let b = try service.store.get(collection: "finance_books",id: book) else { throw AccountLedgerError.invalid("找不到账本。") }; return (b,try service.store.list(collection: "finance_accounts",bookID: book),try id.flatMap { try service.store.get(collection: "finance_plans",id: $0) }) } } }.value; guard !Task.isCancelled, current else { return }; if id != nil && data.2 == nil { throw AccountLedgerError.invalid("预算已删除或尚未到达。") }; root = data.2; accounts = data.1.filter { BudgetUI.text($0,"accountType") == "expense" && $0["archived"] != .bool(true) }; currency = BudgetUI.text(data.0,"currency"); var cal = Calendar(identifier: .gregorian); cal.timeZone = TimeZone(identifier: BudgetUI.text(data.0,"timeZone")) ?? .gmt; let components = cal.dateComponents([.year,.month],from: Date()); let first = String(format: "%04d-%02d-01",components.year ?? 2026,components.month ?? 1); let next = components.month == 12 ? String(format: "%04d-01-01",(components.year ?? 2026) + 1) : String(format: "%04d-%02d-01",components.year ?? 2026,(components.month ?? 1) + 1); name = root.map { BudgetUI.text($0,"name") } ?? "本月预算"; category = root.map { BudgetUI.text($0,"categoryId") } ?? BudgetUI.text(accounts.first,"id"); from = root.map { BudgetUI.text($0,"fromDate") } ?? first; to = root.map { BudgetUI.text($0,"toExclusive") } ?? next; ceiling = root.map { BudgetUI.money(BudgetUI.text($0,"limitMinor"),currency) } ?? "0"; loaded = true
        } catch { if current { failure = error.localizedDescription } }
    }
    private func save() async { guard current, loaded, !posting else { return }; let service = model.runtime.service; let owner = owner; let book = book; let id = id; let title = name; let category = category; let from = from; let to = to; let amount = ceiling; let currency = currency; let revision = BudgetUI.text(root,"revisionId"); let stable = request; posting = true; defer { posting = false }
        do { let result = try await Task.detached { try service.store.inContext(expected: owner) { let minor = try AccountLedgerContract.parseBalance(amount,currency: currency); guard !minor.hasPrefix("-") else { throw AccountLedgerError.invalid("预算额度不能为负。") }; if let id { return try service.updateBudget(bookID: book,id: id,name: title,categoryID: category,from: from,toExclusive: to,limitMinor: minor,expectedRevisionID: revision,requestID: stable) }; return try service.createBudget(bookID: book,name: title,currency: currency,categoryID: category,from: from,toExclusive: to,limitMinor: minor,requestID: stable) } }.value; guard !Task.isCancelled, current else { return }; model.showBudget(BudgetUI.text(result,"id")) } catch { if current { failure = error.localizedDescription } }
    }
}
