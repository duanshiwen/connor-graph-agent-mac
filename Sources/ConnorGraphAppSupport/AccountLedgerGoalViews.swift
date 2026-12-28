import Foundation
import Observation
import SwiftUI
private enum GoalUI {
    typealias Record = [String: ConnorJSONValue]
    #if os(macOS)
    static let height: CGFloat = 40
    #else
    static let height: CGFloat = 48
    #endif
    static func text(_ value: Record?,_ key: String) -> String { AccountLedgerContract.text(value ?? [:],key) }
    static func object(_ value: Record,_ key: String) -> Record? { if case let .object(row)? = value[key] { return row }; return nil }
    static func rows(_ value: Record,_ key: String = "rows") -> [Record] { guard case let .array(rows)? = value[key] else { return [] }; return rows.compactMap { if case let .object(row) = $0 { return row }; return nil } }
    static func integer(_ value: Record,_ key: String) -> Int { AccountLedgerImportDraft.integer(value,key) ?? 0 }
    static func status(_ value: String) -> String { switch value { case "active": return "进行中"; case "paused": return "已暂停"; default: return "已结束" } }
    static func money(_ value: String,_ currency: String) -> String { if currency == "JPY" { return value }; let padded = String(repeating: "0",count: max(0,3-value.utf8.count)) + value; return String(padded.dropLast(2)) + "." + String(padded.suffix(2)) }
}
@MainActor @Observable final class AccountLedgerGoalDraft {
    let original: [String: ConnorJSONValue]?
    let currency: String
    var name: String
    var account: String
    var amount: String
    var date: String
    @ObservationIgnored var requests: [String: String] = [:]
    init(original: [String: ConnorJSONValue]?,currency: String,name: String,account: String,amount: String,date: String) { self.original = original; self.currency = currency; self.name = name; self.account = account; self.amount = amount; self.date = date }
}
@MainActor struct AccountLedgerGoalListView: View {
    @Bindable var model: AccountLedgerFeatureModel
    private let owner: String
    private let book: String
    init(model: AccountLedgerFeatureModel) { self.model = model; owner = model.runtime.contextStamp; book = model.selectedBookID ?? "" }
    private var current: Bool { model.runtime.contextStamp == owner && model.selectedBookID == book && model.section == "储蓄目标" }
    @State private var page: GoalUI.Record = [:]
    @State private var failure: String?
    @State private var generation = 0
    var body: some View {
        VStack(alignment: .leading,spacing: 12) {
            Button { if current { model.selectedGoalID = nil; model.form = "goal-new"; model.detailActive = true } } label: { Text("新建储蓄目标").frame(minHeight: GoalUI.height) }
            Button { if current { model.includeEndedGoals.toggle(); model.goalListOffset = 0 } } label: { Text(model.includeEndedGoals ? "只看未结束目标" : "包括已结束目标").frame(minHeight: GoalUI.height) }
            Text("目标只规划用途，不创造资产、转账或改变余额。")
            ForEach(Array(GoalUI.rows(page).enumerated()),id: \.offset) { _,row in Button { if current { model.showGoal(GoalUI.text(row,"id")) } } label: { Text(GoalUI.text(row,"name") + " · " + GoalUI.status(GoalUI.text(row,"status")) + "\n截止 " + GoalUI.text(row,"dueDate")).frame(maxWidth: .infinity,minHeight: GoalUI.height,alignment: .leading) } }
            if GoalUI.integer(page,"totalCount") == 0 { Text("还没有储蓄目标，可以先为一项想实现的安排定个目标。") }
            if model.goalListOffset > 0 { Button { if current { model.goalListOffset = max(0,model.goalListOffset-30) } } label: { Text("上一页目标").frame(minHeight: GoalUI.height) } }
            if page["hasMore"] == .bool(true) { Button { if current { model.goalListOffset += 30 } } label: { Text("下一页目标").frame(minHeight: GoalUI.height) } }
            Text("账户用途分配 · 共 \(GoalUI.integer(page,"allocationCount")) 份").font(.headline); Text("目标或账户资料缺失时，也可在这里查看并明确释放旧占用。")
            let allocationAccounts = GoalUI.rows(page,"allocationAccounts")
            ForEach(Array(GoalUI.rows(page,"allocationRows").enumerated()),id: \.offset) { _,row in let funding = GoalUI.text(row,"accountId"); let title = allocationAccounts.first(where: { GoalUI.text($0,"id") == funding }).map { GoalUI.text($0,"name") } ?? "原资金账户资料待核对 · " + funding; Button { if current { model.selectedGoalID = nil; model.selectedAllocationAccountID = funding; model.form = "goal-allocation"; model.detailActive = true } } label: { Text(title + " · 分配与释放").frame(maxWidth: .infinity,minHeight: GoalUI.height,alignment: .leading) } }
            if model.allocationListOffset > 0 { Button { if current { model.allocationListOffset = max(0,model.allocationListOffset-20) } } label: { Text("上一页分配清单").frame(minHeight: GoalUI.height) } }
            if page["allocationHasMore"] == .bool(true) { Button { if current { model.allocationListOffset += 20 } } label: { Text("下一页分配清单").frame(minHeight: GoalUI.height) } }

            if let failure { Text(failure).foregroundStyle(.red) }
        }.font(.system(size: 14)).task(id: "\(model.dataRevision)|\(model.goalListOffset)|\(model.includeEndedGoals)|\(model.allocationListOffset)") { await load() }.onDisappear { generation &+= 1 }
    }
    private func load() async {
        guard current else { return }; generation &+= 1; let expected = generation; let owner = owner; let book = book; let service = model.runtime.service; let includeEnded = model.includeEndedGoals; let offset = model.goalListOffset; let allocationOffset = model.allocationListOffset
        do { let value = try await Task.detached { try service.store.inContext(expected: owner) { try service.store.transaction { () throws -> GoalUI.Record in var page = try service.savingsGoals(bookID: book,includeEnded: includeEnded,offset: offset,limit: 30); let allocations = try service.store.list(collection: "finance_plans",bookID: book).filter { GoalUI.text($0,"kind") == "savings_allocation" }.sorted { a,b in let x = GoalUI.text(a,"accountId"),y = GoalUI.text(b,"accountId"); return x == y ? GoalUI.text(a,"id") < GoalUI.text(b,"id") : x < y }; let accounts = try service.store.list(collection: "finance_accounts",bookID: book); page["allocationRows"] = .array(allocations.dropFirst(allocationOffset).prefix(20).map(ConnorJSONValue.object)); page["allocationAccounts"] = .array(accounts.map(ConnorJSONValue.object)); page["allocationCount"] = .number(Double(allocations.count)); page["allocationHasMore"] = .bool(allocationOffset+20 < allocations.count); return page } } }.value; guard !Task.isCancelled,generation == expected,model.runtime.contextStamp == owner,model.selectedBookID == book,model.section == "储蓄目标" else { return }; page = value; failure = nil } catch { if generation == expected,model.runtime.contextStamp == owner,model.selectedBookID == book { failure = error.localizedDescription } }
    }
}
@MainActor struct AccountLedgerGoalDetailView: View {
    @Bindable var model: AccountLedgerFeatureModel
    let id: String
    private let owner: String
    private let book: String
    @State private var view: GoalUI.Record = [:]
    @State private var offset = 0
    @State private var generation = 0
    @State private var posting = false
    @State private var failure: String?
    @State private var pending: String?
    @State private var requests: [String: String] = [:]
    init(model: AccountLedgerFeatureModel,id: String) { self.model = model; self.id = id; owner = model.runtime.contextStamp; book = model.selectedBookID ?? "" }
    private var current: Bool { model.runtime.contextStamp == owner && model.selectedBookID == book && model.selectedGoalID == id && model.section == "储蓄目标" && model.detailActive && model.form.isEmpty }
    var body: some View {
        VStack(alignment: .leading,spacing: 12) {
            Button { if current { model.back() } } label: { Text("← 返回目标列表").frame(minHeight: GoalUI.height) }
            if let goal = GoalUI.object(view,"goal") {
                Text(GoalUI.text(goal,"name")).font(.title2); let currency = GoalUI.text(goal,"currency"); Text("目标额度：" + GoalUI.money(GoalUI.text(goal,"targetMinor"),currency) + " " + currency).font(.headline)
                Text("截止日期：" + GoalUI.text(goal,"dueDate") + " · " + GoalUI.status(GoalUI.text(goal,"status"))); Text("资金账户：" + (GoalUI.object(view,"account").map { GoalUI.text($0,"name") } ?? "尚未到达或已删除")); Text("目标金额不代表已经存入或分配的资产。创建、调整和结束目标不会转账或改变账户余额。")
                Button { if current { model.selectedAllocationAccountID = GoalUI.text(goal,"accountId"); model.form = "goal-allocation" } } label: { Text("查看账户分配与释放").frame(minHeight: GoalUI.height) }
                if view["hasVersionConflict"] == .bool(true) { Text("此目标有版本争议，请先在待核对中处理。") }
                if GoalUI.text(goal,"status") != "ended" {
                    Button { if current { model.form = "goal-edit" } } label: { Text("调整目标").frame(minHeight: GoalUI.height) }
                    Button { pending = GoalUI.text(goal,"status") == "paused" ? "active" : "paused" } label: { Text(GoalUI.text(goal,"status") == "paused" ? "恢复目标" : "暂停目标").frame(minHeight: GoalUI.height) }
                    Button { pending = "ended" } label: { Text("结束目标").frame(minHeight: GoalUI.height) }
                }
                let history = Array(GoalUI.rows(view,"history").reversed()); Text("修订历史 · 共 \(history.count) 条").font(.headline)
                ForEach(Array(history.dropFirst(offset).prefix(20).enumerated()),id: \.offset) { _,row in Text(GoalUI.text(row,"revisionId") + " · " + GoalUI.status(GoalUI.text(row,"status")) + " · 截止 " + GoalUI.text(row,"dueDate")) }
                if offset > 0 { Button { offset = max(0,offset-20) } label: { Text("较新修订").frame(minHeight: GoalUI.height) } }
                if offset+20 < history.count { Button { offset += 20 } label: { Text("较早修订").frame(minHeight: GoalUI.height) } }
                Button { Task { await load() } } label: { Text("重新读取目标").frame(minHeight: GoalUI.height) }
            } else { Text("正在读取目标…") }
            if let failure { Text(failure).foregroundStyle(.red) }
        }.disabled(posting || !current).font(.system(size: 14)).task(id: model.dataRevision) { await load() }.onDisappear { generation &+= 1; pending = nil }
        .confirmationDialog("保存目标状态？",isPresented: Binding(get: { pending != nil },set: { if !$0 { pending = nil } })) { if let status = pending { Button("确认保存") { Task { await save(status) } } }; Button("返回",role: .cancel) {} } message: { Text("只改变这项目标的状态，不转账、不改变账户余额。结束后不能恢复为进行中。") }
    }
    private func load() async {
        guard current,!posting else { return }; generation &+= 1; let expected = generation; let service = model.runtime.service; let owner = owner; let book = book; let id = id
        do { let value = try await Task.detached { try service.store.inContext(expected: owner) { try service.store.transaction { () throws -> GoalUI.Record in
            guard let goal = try service.store.get(collection: "finance_plans",id: id),GoalUI.text(goal,"bookId") == book,GoalUI.text(goal,"kind") == "savings_goal" else { throw AccountLedgerError.invalid("目标已删除或尚未到达。") }; let account = try service.store.get(collection: "finance_accounts",id: GoalUI.text(goal,"accountId")); let history = try service.store.history(collection: "finance_plans",id: id); let conflicts = try service.store.conflicts(bookID: book); return ["goal": .object(goal),"account": account.map(ConnorJSONValue.object) ?? .null,"history": .array(history.map(ConnorJSONValue.object)),"hasVersionConflict": .bool(conflicts.contains { GoalUI.text($0,"collection") == "finance_plans" && GoalUI.text($0,"id") == id })]
        } } }.value; guard !Task.isCancelled,current,generation == expected else { return }; view = value; failure = nil } catch { if current,generation == expected { failure = error.localizedDescription } }
    }
    private func save(_ status: String) async {
        guard current,!posting,let goal = GoalUI.object(view,"goal") else { return }; let expected = generation; let owner = owner; let book = book; let id = id; let parent = GoalUI.text(goal,"revisionId"); let service = model.runtime.service; let intent = status + "|" + parent; let request = requests[intent] ?? UUID().uuidString; requests[intent] = request; pending = nil; posting = true
        do { _ = try await Task.detached { try service.store.inContext(expected: owner) { try service.setSavingsGoalStatus(bookID: book,id: id,status: status,expectedRevisionID: parent,requestID: request) } }.value; guard !Task.isCancelled,current,generation == expected else { posting = false; return }; posting = false; model.reload(); await load() } catch { posting = false; if current,generation == expected { failure = error.localizedDescription } }
    }
}
@MainActor struct AccountLedgerGoalForm: View {
    @Bindable var model: AccountLedgerFeatureModel
    private let owner: String
    private let book: String
    private let id: String?
    private let form: String
    @State private var draft: AccountLedgerGoalDraft?
    @State private var currentRoot: GoalUI.Record?
    @State private var accounts: [GoalUI.Record] = []
    @State private var generation = 0
    @State private var posting = false
    @State private var failure: String?
    init(model: AccountLedgerFeatureModel) { self.model = model; owner = model.runtime.contextStamp; book = model.selectedBookID ?? ""; id = model.selectedGoalID; form = model.form }
    private var key: String { owner + "|" + book + "|" + (id ?? "new") }
    private var current: Bool { model.runtime.contextStamp == owner && model.selectedBookID == book && model.selectedGoalID == id && model.form == form && model.section == "储蓄目标" && model.detailActive }
    var body: some View {
        VStack(alignment: .leading,spacing: 12) {
            Button { if current { model.back() } } label: { Text("← 返回（保留草稿）").frame(minHeight: GoalUI.height) }; Text(id == nil ? "新建储蓄目标" : "调整储蓄目标").font(.title2); Text("只设目标，不转账、不改变余额。绑定资金账户和币种后不能改写。")
            if let draft {
                if id != nil,GoalUI.text(draft.original,"revisionId") != GoalUI.text(currentRoot,"revisionId") { Text("目标已更新，草稿已保留；请重新读取当前版本后核对。") }
                TextField("目标名称",text: Binding(get: { draft.name },set: { draft.name = $0 })).textFieldStyle(.roundedBorder).frame(minHeight: GoalUI.height)
                TextField("目标金额（" + draft.currency + "）",text: Binding(get: { draft.amount },set: { draft.amount = $0 })).textFieldStyle(.roundedBorder).frame(minHeight: GoalUI.height)
                TextField("截止日期 yyyy-MM-dd",text: Binding(get: { draft.date },set: { draft.date = $0 })).textFieldStyle(.roundedBorder).frame(minHeight: GoalUI.height)
                if id == nil { Picker("资金资产账户",selection: Binding(get: { draft.account },set: { draft.account = $0 })) { Text("请选择").tag(""); ForEach(Array(accounts.enumerated()),id: \.offset) { _,account in Text(GoalUI.text(account,"name")).tag(GoalUI.text(account,"id")) } }.frame(minHeight: GoalUI.height) } else { Text("绑定资金账户：" + draft.account) }
                Button { model.goalDrafts.removeValue(forKey: key); self.draft = nil; Task { await load() } } label: { Text("放弃草稿并重新读取").frame(minHeight: GoalUI.height) }
                Button { Task { await save(draft) } } label: { Text("保存目标").frame(minHeight: GoalUI.height) }
            } else { Text("正在读取资金账户…") }
            if let failure { Text(failure).foregroundStyle(.red) }
        }.disabled(posting || !current).font(.system(size: 14)).task(id: model.dataRevision) { await load() }.onDisappear { generation &+= 1 }
    }
    private func load() async {
        guard current,!posting else { return }; generation &+= 1; let expected = generation; let owner = owner; let book = book; let id = id; let service = model.runtime.service
        do { let data = try await Task.detached { try service.store.inContext(expected: owner) { try service.store.transaction { () throws -> (GoalUI.Record,[GoalUI.Record],GoalUI.Record?) in
            guard let value = try service.store.get(collection: "finance_books",id: book) else { throw AccountLedgerError.invalid("找不到账本。") }; let accountRows = try service.store.list(collection: "finance_accounts",bookID: book); let goal = try id.flatMap { try service.store.get(collection: "finance_plans",id: $0) }; if id != nil && goal == nil { throw AccountLedgerError.invalid("目标已删除。") }; if let goal { guard GoalUI.text(goal,"bookId") == book,GoalUI.text(goal,"kind") == "savings_goal" else { throw AccountLedgerError.invalid("目标已变化。") } }; return (value,accountRows,goal)
        } } }.value; guard !Task.isCancelled,current,generation == expected else { return }; currentRoot = data.2; accounts = data.1.filter { GoalUI.text($0,"accountType") == "asset" && GoalUI.text($0,"id") != book + "_receivable" && $0["archived"] != .bool(true) }
            if let cached = model.goalDrafts[key] { draft = cached } else { let goal = data.2; let currency = goal.map { GoalUI.text($0,"currency") } ?? GoalUI.text(data.0,"currency"); let formatter = DateFormatter(); formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.calendar = Calendar(identifier: .gregorian); formatter.timeZone = TimeZone(identifier: GoalUI.text(data.0,"timeZone")); formatter.dateFormat = "yyyy-MM-dd"; let fresh = AccountLedgerGoalDraft(original: goal,currency: currency,name: GoalUI.text(goal,"name"),account: goal.map { GoalUI.text($0,"accountId") } ?? accounts.first.map { GoalUI.text($0,"id") } ?? "",amount: goal.map { GoalUI.money(GoalUI.text($0,"targetMinor"),currency) } ?? "",date: goal.map { GoalUI.text($0,"dueDate") } ?? formatter.string(from: Date())); model.goalDrafts[key] = fresh; draft = fresh }; failure = nil
        } catch { if current,generation == expected { failure = error.localizedDescription } }
    }
    private func save(_ draft: AccountLedgerGoalDraft) async {
        guard current,!posting else { return }; let expected = generation; let owner = owner; let book = book; let id = id; let service = model.runtime.service
        do { let target = try AccountLedgerContract.parseAmount(draft.amount,currency: draft.currency); let name = draft.name; let account = draft.account; let currency = draft.currency; let date = draft.date; let parent = GoalUI.text(draft.original,"revisionId"); let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]; let intent = try encoder.encode(["id": id ?? "","name": name,"targetMinor": target,"dueDate": date,"accountId": account,"currency": currency,"parentRevisionId": parent]).base64EncodedString(); let request = draft.requests[intent] ?? UUID().uuidString; draft.requests[intent] = request; posting = true
            let result = try await Task.detached { try service.store.inContext(expected: owner) { if let id { return try service.updateSavingsGoal(bookID: book,id: id,name: name,targetMinor: target,dueDate: date,expectedRevisionID: parent,requestID: request) }; return try service.createSavingsGoal(bookID: book,accountID: account,name: name,currency: currency,targetMinor: target,dueDate: date,requestID: request) } }.value
            guard !Task.isCancelled,current,generation == expected else { posting = false; return }; posting = false; model.goalDrafts.removeValue(forKey: key); model.showGoal(GoalUI.text(result,"id"))
        } catch { posting = false; if current,generation == expected { failure = error.localizedDescription } }
    }
}
