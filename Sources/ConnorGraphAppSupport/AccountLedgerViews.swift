import SwiftUI
import UniformTypeIdentifiers

private func ledgerText(_ record: [String: ConnorJSONValue]?, _ key: String) -> String { record.map { AccountLedgerContract.text($0, key) } ?? "" }
func ledgerMoney(_ value: String, _ currency: String) -> String {
    guard let n = Decimal(string: value) else { return "0" }
    if currency == "JPY" { return NSDecimalNumber(decimal: n).stringValue }
    let absolute = NSDecimalNumber(decimal: abs(n)).stringValue
    let padded = String(repeating: "0", count: max(0, 3 - absolute.count)) + absolute
    let split = padded.index(padded.endIndex, offsetBy: -2)
    return (n < 0 ? "−" : "") + String(padded[..<split]) + "." + String(padded[split...])
}
private func ledgerToday(zone: String) -> String { let formatter = DateFormatter(); formatter.calendar = Calendar(identifier: .gregorian); formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.timeZone = TimeZone(identifier: zone) ?? .gmt; formatter.dateFormat = "yyyy-MM-dd"; return formatter.string(from: Date()) }
private func ledgerJSON(_ value: ConnorJSONValue?) -> String { guard let value, let data = try? JSONEncoder().encode(value) else { return "无" }; return String(decoding: data,as: UTF8.self) }
private struct LedgerResolutionChoice { let scope: String; let bookID: String?; let conflict: [String: ConnorJSONValue]; let keepLocal: Bool }
#if os(macOS)
private let ledgerOperationHeight: CGFloat = 40
#else
private let ledgerOperationHeight: CGFloat = 48
#endif
@MainActor public struct AccountLedgerListView: View {
    @Bindable private var model: AccountLedgerFeatureModel
    private let onBack: () -> Void
    public init(model: AccountLedgerFeatureModel, onBack: @escaping () -> Void) { self.model = model; self.onBack = onBack }
    public var body: some View {
        ScrollView { VStack(alignment: .leading,spacing: 12) {
            if model.listSection == nil { Button("‹ 工作台",action: onBack).frame(minHeight: 48) }
            if let section = model.listSection {
                Button("‹ 财务") { model.open("总览") }.frame(minHeight: 48)
                Text(ledgerText(model.selectedBook,"name") + " · " + section).font(.title2)
                switch section {
                case "流水": transactionList
                case "账户": accountList
                case "收支分类": categoryList
                case "周期计划": AccountLedgerScheduleListView(model: model).id("schedule-list|" + model.runtime.contextStamp + "|" + (model.selectedBookID ?? ""))
                case "储蓄目标": AccountLedgerGoalListView(model: model).id("goal-list|" + model.runtime.contextStamp + "|" + (model.selectedBookID ?? ""))
                case "预算": AccountLedgerBudgetListView(model: model).id("budget-list|" + model.runtime.contextStamp + "|" + (model.selectedBookID ?? ""))
                case "导入草稿": importDraftList
                default: conflictList
                }
            } else {
                Button {
                    let session = model.homeSession(model.selectedBookID ?? "")
                    session.reviewing = false
                    session.analyzing = false
                    session.weekdays = false
                    model.open("总览")
                } label: {
                    Label("财务",systemImage:"wallet.pass").frame(maxWidth:.infinity,minHeight:48,alignment:.leading)
                }.buttonStyle(.plain).padding(.horizontal,10)
                    .background(Color.accentColor.opacity(0.13),in:RoundedRectangle(cornerRadius:10))
                let local = model.homeSession(model.selectedBookID ?? "")
                if !local.masked && !local.questions.isEmpty {
                    Text("最近提问").font(.caption).foregroundStyle(.secondary)
                    ForEach(local.questions,id:\.self) { question in
                        Button(question) { local.input = question; model.open("总览") }
                            .disabled(local.busy || local.restoreFailed || !local.lines.isEmpty || !local.input.isEmpty)
                            .frame(minHeight:44)
                    }
                }
            }
            if let error = model.errorMessage { Text(error).foregroundStyle(.red) }
        }.padding(16) }
    }
    private func filterPicker(_ title:String,types:[String],selection:Binding<String>) -> some View {
        Picker(title,selection:selection) {
            Text("全部").tag("")
            ForEach(model.accounts.filter { types.contains(ledgerText($0,"accountType")) },id:\.ledgerID) { account in
                Text(ledgerText(account,"name")).tag(ledgerText(account,"id"))
            }
        }.pickerStyle(.menu).frame(minHeight:ledgerOperationHeight)
    }
    private var filteredTransactions: [[String:ConnorJSONValue]] {
        model.transactions.filter { row in
            guard row["voided"] != .bool(true), ledgerText(row,"businessDate").hasPrefix(model.ledgerDateFilter),
                  model.query.isEmpty || ledgerText(row,"note").localizedCaseInsensitiveContains(model.query) else { return false }
            guard case .array(let entries)? = row["entries"] else { return false }
            let ids = entries.compactMap { entry -> String? in
                guard case .object(let item) = entry else { return nil }
                return ledgerText(item,"accountId")
            }
            return (model.ledgerPaymentFilter.isEmpty || ids.contains(model.ledgerPaymentFilter))
                && (model.ledgerCategoryFilter.isEmpty || ids.contains(model.ledgerCategoryFilter))
        }.sorted { ledgerText($0,"businessDate") > ledgerText($1,"businessDate") }
    }
    private var transactionList: some View {
        VStack(alignment: .leading,spacing: 8) {
            Button("记一笔") { model.form = "record"; model.detailActive = true }.frame(minHeight: ledgerOperationHeight)
            TextField("搜索备注",text:$model.query).textFieldStyle(.roundedBorder).frame(minHeight:ledgerOperationHeight)
            TextField("日期或月份 · YYYY-MM-DD",text:$model.ledgerDateFilter).textFieldStyle(.roundedBorder).frame(minHeight:ledgerOperationHeight)
            filterPicker("账户",types:["asset","liability"],selection:$model.ledgerPaymentFilter)
            filterPicker("分类",types:["expense","income"],selection:$model.ledgerCategoryFilter)
            let rows = filteredTransactions
            ForEach(Array(rows.prefix(model.ledgerVisibleCount)),id: \.ledgerID) { tx in Button { model.showTransaction(ledgerText(tx,"id")) } label: { Text(ledgerText(tx,"businessDate") + " · " + ledgerText(tx,"note") + " · " + ledgerText(tx,"kind")).frame(maxWidth: .infinity,minHeight: ledgerOperationHeight,alignment: .leading) } }
            if rows.count > model.ledgerVisibleCount { Button("显示更多") { model.ledgerVisibleCount += 100 } }
            if rows.isEmpty { Text(model.transactions.isEmpty ? "记下第一笔后，就能在这里查看。" : "没有符合条件的记录。").foregroundStyle(.secondary) }
        }
    }
    private var accountList: some View {
        VStack(alignment: .leading,spacing: 8) {
            Button("新增账户") { model.form = "account"; model.detailActive = true }.frame(minHeight: ledgerOperationHeight)
            ForEach(model.accounts.filter { ["asset","liability"].contains(ledgerText($0,"accountType")) },id: \.ledgerID) { account in Button { model.showAccount(ledgerText(account,"id")) } label: { Text(ledgerText(account,"name") + (account["archived"] == .bool(true) ? " · 已归档" : "") + (account["openingKnown"] == .bool(true) ? "" : " · 期初未知")).frame(maxWidth: .infinity,minHeight: ledgerOperationHeight,alignment: .leading) } }
        }
    }
    private var categoryList: some View {
        VStack(alignment: .leading,spacing: 8) {
            Button("新增分类") { model.selectedAccountID = nil; model.selectedTransactionID = nil; model.form = "category"; model.detailActive = true }.frame(minHeight: ledgerOperationHeight)
            ForEach(model.accounts.filter { ["expense","income"].contains(ledgerText($0,"accountType")) },id: \.ledgerID) { category in
                Button { model.showCategory(ledgerText(category,"id")) } label: { Text((ledgerText(category,"accountType") == "expense" ? "支出 · " : "收入 · ") + ledgerText(category,"name") + (category["archived"] == .bool(true) ? " · 已归档" : "")).frame(maxWidth: .infinity,minHeight: ledgerOperationHeight,alignment: .leading) }
            }
        }
    }
    private var importDraftList: some View {
        VStack(alignment: .leading,spacing: 8) {
            Button("选择文件生成草稿") { model.selectedIdentityPlanID = nil; model.selectedBatchID = nil; model.selectedReviewID = nil; model.selectedDraftID = nil; model.form = "csv-draft"; model.detailActive = true }.frame(minHeight: ledgerOperationHeight)
            Text("已保存核对决定").font(.headline)
            ForEach(Array(model.reviews.prefix(200)),id: \.ledgerID) { review in Button { model.showReview(ledgerText(review,"id")) } label: { Text(AccountLedgerReviewUI.time(ledgerText(review,"recordedAt")) + " · " + AccountLedgerReviewUI.counts(review)).frame(maxWidth: .infinity,minHeight: ledgerOperationHeight,alignment: .leading) } }
            Text("身份核对快照 · 不入账").font(.headline)
            ForEach(Array(model.identityPlans.prefix(200)),id: \.ledgerID) { plan in Button { model.showIdentityPlan(ledgerText(plan,"id")) } label: { Text(AccountLedgerReviewUI.time(ledgerText(plan,"recordedAt")) + " · " + AccountLedgerIdentityPlanUI.counts(plan)).frame(maxWidth: .infinity,minHeight: ledgerOperationHeight,alignment: .leading) } }
            Text("正式入账批次").font(.headline)
            ForEach(Array(model.batches.prefix(200)),id: \.ledgerID) { batch in Button { model.showBatch(ledgerText(batch,"id")) } label: { Text(AccountLedgerReviewUI.time(ledgerText(batch,"recordedAt")) + " · " + ledgerText(batch,"sourceName") + " · " + AccountLedgerBatchUI.counts(batch)).frame(maxWidth: .infinity,minHeight: ledgerOperationHeight,alignment: .leading) } }
            Text("原始草稿").font(.headline)
            ForEach(Array(model.drafts.prefix(200)),id: \.ledgerID) { draft in Button { model.showDraft(ledgerText(draft,"id")) } label: { Text(ledgerText(draft,"sourceName") + " · " + ledgerJSON(draft["rowCount"]) + " 行 · 草稿").frame(maxWidth: .infinity,minHeight: ledgerOperationHeight,alignment: .leading) } }
            if model.drafts.isEmpty && model.reviews.isEmpty && model.identityPlans.isEmpty && model.batches.isEmpty { Text("还没有导入草稿。可先读取 UTF-8 的 CSV 或分隔文本，再核对原始行。") }
        }
    }
    private var conflictList: some View {
        VStack(alignment: .leading,spacing: 8) {
            Button("刷新待核对项") { model.reload() }.frame(minHeight: ledgerOperationHeight)
            if model.conflicts.isEmpty { Text("当前没有同步版本冲突。") }
            ForEach(model.conflicts,id: \.ledgerConflictKey) { conflict in Button { model.showConflict(conflict.ledgerConflictKey) } label: { Text("同步版本 · " + ledgerText(conflict,"collection") + " · " + ledgerText(conflict,"id")).frame(maxWidth: .infinity,minHeight: ledgerOperationHeight,alignment: .leading) } }
            if case .array(let values)? = model.summary["pendingAccountIds"] {
                let ids = Set(values.compactMap { value -> String? in if case .string(let id) = value { return id }; return nil })
                ForEach(model.accounts.filter { ids.contains(ledgerText($0,"id")) },id: \.ledgerID) { a in Button { model.showAccount(ledgerText(a,"id")) } label: { Text("账户依赖 · " + ledgerText(a,"name")).frame(maxWidth: .infinity,minHeight: ledgerOperationHeight,alignment: .leading) } }
            }
            if case .array(let values)? = model.summary["pendingTransactionIds"] {
                let ids = Set(values.compactMap { value -> String? in if case .string(let id) = value { return id }; return nil })
                if !ids.isEmpty { Text("依赖或关联流水待核对").font(.headline) }
                ForEach(model.transactions.filter { ids.contains(ledgerText($0,"id")) },id: \.ledgerID) { tx in Button { model.showTransaction(ledgerText(tx,"id")) } label: { Text(ledgerText(tx,"businessDate") + " · " + ledgerText(tx,"note")).frame(maxWidth: .infinity,minHeight: ledgerOperationHeight,alignment: .leading) } }
            }
        }
    }
}
private extension Dictionary where Key == String, Value == ConnorJSONValue {
    var ledgerID: String { AccountLedgerContract.text(self,"id") }
    var ledgerConflictKey: String { AccountLedgerContract.text(self,"collection") + "|" + ledgerID }
}
@MainActor public struct AccountLedgerDetailView: View {
    @Bindable private var model: AccountLedgerFeatureModel
    private let voice: (any LedgerVoiceSource)?
    private let yellow: Color
    private let surface: Color
    private let onAccent: Color
    private let onExit: (() -> Void)?
    @State private var externalSources = false
    @State private var pendingVoid: [String: ConnorJSONValue]?
    @State private var pendingVoidScope = ""
    @State private var pendingVoidBook: String?
    @State private var pendingResolution: LedgerResolutionChoice?
    public init(model: AccountLedgerFeatureModel, voice: (any LedgerVoiceSource)? = nil, yellow: Color = .yellow, surface: Color = .clear, onAccent: Color = .white, onExit: (() -> Void)? = nil) {
        self.model = model
        self.voice = voice
        self.yellow = yellow
        self.surface = surface
        self.onAccent = onAccent
        self.onExit = onExit
    }
    public var body: some View {
        if model.section == "总览" && model.form.isEmpty {
            let book = model.selectedBookID ?? ""
            let stamp = model.runtime.contextStamp
            if model.dataScope == stamp {
                AccountLedgerHome(model:model,session:model.homeSession(book),book:book,owner:stamp,source:voice,yellow:yellow,surface:surface,onAccent:onAccent,onExit:onExit)
                    .id(stamp+"|"+book)
            } else { ProgressView().task { model.reload() } }
        } else { detailBody }
    }
    private var detailBody: some View {
        ScrollView { VStack(alignment: .leading,spacing: 16) {
            if model.listSection != nil && !model.detailActive && model.form.isEmpty { Text("选择列表中的一项查看详情。") }
            else if model.form == "book" || model.selectedBookID == nil { AccountLedgerFormView(model: model,kind: "book").id("book|" + model.runtime.contextStamp) }
            else if model.form == "schedule-new" || model.form == "schedule-edit" { AccountLedgerScheduleForm(model: model).id(model.form + "|" + model.runtime.contextStamp + "|" + (model.selectedBookID ?? "") + "|" + (model.selectedScheduleID ?? "")) }
            else if model.form == "goal-allocation" { AccountLedgerAllocationForm(model: model).id("allocation|" + model.runtime.contextStamp + "|" + (model.selectedBookID ?? "") + "|" + (model.selectedAllocationAccountID ?? "")) }
            else if model.form == "goal-new" || model.form == "goal-edit" { AccountLedgerGoalForm(model: model).id(model.form + "|" + model.runtime.contextStamp + "|" + (model.selectedBookID ?? "") + "|" + (model.selectedGoalID ?? "")) }
            else if model.form == "budget-alert" || model.form == "budget-alert-list" { if let id = model.selectedBudgetID { AccountLedgerAlertView(model: model,id: id).id(model.runtime.contextStamp + "|" + (model.selectedBookID ?? "") + "|" + id) } }
            else if model.form == "budget-carry" || model.form == "budget-carry-list" { if let id = model.selectedBudgetID { AccountLedgerCarryView(model: model,id: id).id(model.runtime.contextStamp + "|" + (model.selectedBookID ?? "") + "|" + id) } }
            else if model.form == "budget-new" || model.form == "budget-edit" { AccountLedgerBudgetForm(model: model).id(model.form + "|" + model.runtime.contextStamp + "|" + (model.selectedBookID ?? "") + "|" + (model.selectedBudgetID ?? "")) }
            else if model.form == "csv-draft" { AccountLedgerCSVDraftForm(model: model).id("csv-draft|" + model.runtime.contextStamp + "|" + (model.selectedBookID ?? "")) }
            else if model.form == "opening" {
                if let account = model.accounts.first(where: { ledgerText($0,"id") == model.selectedAccountID }) { AccountLedgerOpeningView(model: model,account: account).id(model.runtime.contextStamp + "|" + (model.selectedBookID ?? "") + "|" + ledgerText(account,"id")) }
                else { Text("账户读取中，请稍后重试。") }
            }
            else if model.form == "adjust", let accountID = model.selectedAccountID { AccountLedgerBalanceAdjustmentView(model: model,accountID: accountID).id("adjust|" + model.runtime.contextStamp + "|" + (model.selectedBookID ?? "") + "|" + accountID) }
            else if model.form == "reconcile", let accountID = model.selectedAccountID { AccountLedgerReconciliationView(model: model,accountID: accountID).id(model.runtime.contextStamp + "|" + (model.selectedBookID ?? "") + "|" + accountID) }
            else if model.form == "category" { AccountLedgerCategoryForm(model: model).id("category|" + model.runtime.contextStamp + "|" + (model.selectedBookID ?? "")) }
            else if model.form == "category-rename" {
                if let category = model.accounts.first(where: { ledgerText($0,"id") == model.selectedAccountID }) { AccountLedgerCategoryForm(model: model,category: category).id("category-rename|" + model.runtime.contextStamp + "|" + (model.selectedBookID ?? "") + "|" + ledgerText(category,"id")) }
                else { Text("分类读取中，请稍后重试。") }
            }
            else if !model.form.isEmpty { AccountLedgerFormView(model: model,kind: model.form).id(model.form + "|" + model.runtime.contextStamp + "|" + (model.selectedBookID ?? "")) }
            else {
                Text(ledgerText(model.selectedBook,"name") + " · " + model.section).font(.title2)
                if let error = model.errorMessage { Text(error).foregroundStyle(.red) }
                switch model.section {
                case "导入草稿": if let id = model.selectedIdentityPlanID { AccountLedgerCSVIdentityPlanDetailView(model: model,id: id).id("identity-plan|" + model.runtime.contextStamp + "|" + (model.selectedBookID ?? "") + "|" + id) } else if let id = model.selectedBatchID { AccountLedgerCSVBatchDetailView(model: model,id: id).id("batch|" + model.runtime.contextStamp + "|" + (model.selectedBookID ?? "") + "|" + id) } else if let id = model.selectedReviewID { AccountLedgerCSVReviewDetailView(model: model,id: id).id("review|" + model.runtime.contextStamp + "|" + (model.selectedBookID ?? "") + "|" + id) } else if let id = model.selectedDraftID { AccountLedgerCSVDraftDetail(model: model,id: id).id("draft|" + model.runtime.contextStamp + "|" + (model.selectedBookID ?? "") + "|" + id) } else { Text("选择导入列表中的一项查看草稿。") }
                case "流水": transactionContent
                case "账户": accountContent
                case "收支分类": categoryContent
                case "周期计划": if let id = model.selectedScheduleID { AccountLedgerScheduleDetailView(model: model,id: id).id("schedule-detail|" + model.runtime.contextStamp + "|" + (model.selectedBookID ?? "") + "|" + id) } else { Text("选择计划查看详情。") }
                case "储蓄目标": if let id = model.selectedGoalID { AccountLedgerGoalDetailView(model: model,id: id).id("goal-detail|" + model.runtime.contextStamp + "|" + (model.selectedBookID ?? "") + "|" + id) }
                case "预算": if let id = model.selectedBudgetID { AccountLedgerBudgetDetailView(model: model,id: id).id("budget-detail|" + model.runtime.contextStamp + "|" + (model.selectedBookID ?? "") + "|" + id) } else { Text("选择预算查看详情。") }
                case "待核对": conflictContent
                default: EmptyView()
                }
            }
        }.padding(24).frame(maxWidth: 960,alignment: .leading).frame(maxWidth: .infinity,alignment: .topLeading) }
        .onChange(of: model.selectedBookID) { _, _ in pendingVoid = nil; pendingResolution = nil; externalSources = false }
        .onChange(of: model.dataScope) { _, _ in pendingVoid = nil; pendingResolution = nil; externalSources = false }
        .onChange(of: model.selectedTransactionID) { _, _ in pendingVoid = nil; pendingResolution = nil; externalSources = false }
        .onChange(of: model.form) { _, _ in pendingVoid = nil; pendingResolution = nil; externalSources = false }
        .onChange(of: model.section) { _, _ in pendingVoid = nil; pendingResolution = nil; externalSources = false }
        .confirmationDialog(ledgerText(pendingVoid,"kind") == "adjustment" ? "撤销未采用的调整候选？" : ledgerText(pendingVoid,"kind") == "opening" ? "撤销未采用的期初候选？" : "撤销这笔流水？",isPresented: Binding(get: { pendingVoid != nil },set: { if !$0 { pendingVoid = nil } })) {
            if let tx = pendingVoid {
                Button(ledgerText(tx,"kind") == "opening" ? "撤销候选" : "撤销流水",role: .destructive) {
                    let opening = ledgerText(tx,"kind") == "opening"; let adjustment = ledgerText(tx,"kind") == "adjustment"
                    let id = ledgerText(tx,"id"); let revision = ledgerText(tx,"revisionId"); let request = UUID().uuidString; let owner = pendingVoidScope; let book = pendingVoidBook
                    Task { guard model.runtime.contextStamp == owner, model.selectedBookID == book, model.selectedTransactionID == id, model.section == "流水", model.form.isEmpty, model.detailActive else { pendingVoid = nil; return }; if await model.perform({ guard $0.store.contextStamp == owner else { throw AccountLedgerError.invalid("账号已切换。") }; if adjustment { try $0.discardAdjustmentCandidate(bookID: book ?? "",id: id,expectedRevision: revision,requestID: request) } else if opening { try $0.discardOpeningCandidate(bookID: book ?? "",id: id,expectedRevision: revision,requestID: request) } else { try $0.void(id: id,expectedRevision: revision,requestID: request) } }) { model.back() }; pendingVoid = nil }
                }
            }
            Button("保留",role: .cancel) { pendingVoid = nil }
        } message: { Text(ledgerText(pendingVoid,"kind") == "adjustment" ? "保留候选原记录和修订历史，不改动账户已采用的余额调整链。" : ledgerText(pendingVoid,"kind") == "opening" ? "保留候选原记录和修订历史，不改动账户已采用的期初。" : "撤销后不再计入汇总，变更历史仍然保留。") }
        .confirmationDialog("采用已核对的版本？",isPresented: Binding(get: { pendingResolution != nil },set: { if !$0 { pendingResolution = nil } })) {
            if let choice = pendingResolution, case .number(let version)? = choice.conflict["version"], let expected = Int64(exactly: version) {
                Button(choice.keepLocal ? "保留本机版本" : "采用云端版本") {
                    let collection = ledgerText(choice.conflict,"collection"); let id = ledgerText(choice.conflict,"id"); let keep = choice.keepLocal; let request = UUID().uuidString
                    Task { guard model.runtime.contextStamp == choice.scope, model.selectedBookID == choice.bookID else { pendingResolution = nil; return }; if await model.perform({ guard $0.store.contextStamp == choice.scope else { throw AccountLedgerError.invalid("账号已切换。") }; try $0.store.resolve(collection: collection,id: id,expectedVersion: expected,keepLocal: keep,requestID: request) }) { model.back() }; pendingResolution = nil }
                }
            }
            Button("取消",role: .cancel) { pendingResolution = nil }
        } message: { Text("选择绑定当前云端版本；版本变化后需要重新核对。本机修订历史仍会保留。") }
    }
    @ViewBuilder private var transactionContent: some View {
        if externalSources, let id = model.selectedTransactionID {
            AccountLedgerExternalSourcesView(model: model,transactionID: id,isCurrent: { externalSources && model.selectedTransactionID == id && model.detailActive && model.form.isEmpty },onBack: { externalSources = false },onOpenTransaction: { id in externalSources = false; model.showTransaction(id) }).id("sources|" + model.runtime.contextStamp + "|" + (model.selectedBookID ?? "") + "|" + id)
        } else {
            Button("← 返回列表") { model.back() }.frame(minHeight: ledgerOperationHeight)
            if let tx = model.transactions.first(where: { ledgerText($0,"id") == model.selectedTransactionID }) {
                let owner = model.dataScope; let book = model.selectedBookID
                Text(ledgerText(tx,"businessDate") + " · " + ledgerText(tx,"note"))
                Button("查看或核对账单来源") { externalSources = true }.frame(minHeight: ledgerOperationHeight)
                if case .array(let entries)? = tx["entries"] { ForEach(Array(entries.enumerated()),id: \.offset) { _, value in if case .object(let entry) = value { Text(ledgerText(model.accounts.first { ledgerText($0,"id") == ledgerText(entry,"accountId") },"name") + "  " + ledgerMoney(ledgerText(entry,"amountMinor"),model.currency)) } } }
                Text("来源记录：" + ledgerText(tx,"id")).textSelection(.enabled)
                if ledgerText(tx,"kind") == "opening" {
                    if model.canDiscardOpeningCandidate(tx) { Button("撤销未采用的期初候选",role: .destructive) { pendingVoidScope = owner; pendingVoidBook = book; pendingVoid = tx }.frame(minHeight: ledgerOperationHeight) }
                    else { Text("已采用的期初保留不改写；未采用候选须先完成账户版本核对。") }
                } else if ledgerText(tx,"kind") == "adjustment" {
                    Text("调整前余额：" + ledgerMoney(ledgerText(tx,"ledgerMinor"),model.currency) + " · 对账单余额：" + ledgerMoney(ledgerText(tx,"observedMinor"),model.currency))
                    Text("核对依据：" + ledgerText(tx,"basis")).textSelection(.enabled)
                    if model.canDiscardAdjustmentCandidate(tx) { Button("撤销未采用的调整候选",role: .destructive) { pendingVoidScope = owner; pendingVoidBook = book; pendingVoid = tx }.frame(minHeight: ledgerOperationHeight) }
                    else { Text("已采用调整保留不改写；候选须先核对账户版本，并从末端依次处置。") }
                } else { Button("撤销流水",role: .destructive) { pendingVoidScope = owner; pendingVoidBook = book; pendingVoid = tx }.frame(minHeight: ledgerOperationHeight).disabled(tx["voided"] == .bool(true)) }
            } else { Text("流水已变更或删除，请返回列表重新选择。") }
        }
    }
    @ViewBuilder private var categoryContent: some View {
        Button("← 返回分类列表") { model.back() }.frame(minHeight: ledgerOperationHeight)
        if let category = model.accounts.first(where: { ledgerText($0,"id") == model.selectedAccountID && ["expense","income"].contains(ledgerText($0,"accountType")) }) {
            let owner = model.dataScope; let book = model.selectedBookID; let id = ledgerText(category,"id"); let revision = ledgerText(category,"revisionId"); let archived = category["archived"] == .bool(true)
            Text(ledgerText(category,"name")).font(.title3); Text(ledgerText(category,"accountType") == "expense" ? "支出分类" : "收入分类"); Text(archived ? "已归档" : "正在使用"); Text("重命名保留原流水归类；归档保留历史，新的记账不能再选择该分类。"); Text("来源记录：" + id).textSelection(.enabled)
            Button("重命名分类") { model.form = "category-rename"; model.detailActive = true }.frame(minHeight: ledgerOperationHeight)
            Button(archived ? "重新启用分类" : "归档分类") {
                let request = UUID().uuidString
                Task { guard model.runtime.contextStamp == owner, model.selectedBookID == book else { return }; if await model.perform({ service in guard service.store.contextStamp == owner else { throw AccountLedgerError.invalid("账号已切换。") }; try service.setCategoryArchived(bookID: book ?? "",id: id,archived: !archived,expectedRevision: revision,requestID: request) }), model.selectedBookID == book { model.showCategory(id) } }
            }.frame(minHeight: ledgerOperationHeight).disabled(model.saving)
            let rows = model.transactions.filter { tx in guard case .array(let values)? = tx["entries"] else { return false }; return values.contains { value in if case .object(let entry) = value { return ledgerText(entry,"accountId") == id }; return false } }.sorted { ledgerText($0,"businessDate") > ledgerText($1,"businessDate") }
            if !rows.isEmpty { Text("最近关联流水").font(.headline) }
            ForEach(Array(rows.prefix(20)),id: \.ledgerID) { tx in Button { model.showTransaction(ledgerText(tx,"id")) } label: { Text(ledgerText(tx,"businessDate") + " · " + ledgerText(tx,"note") + (tx["voided"] == .bool(true) ? " · 已撤销" : "")).frame(maxWidth: .infinity,minHeight: ledgerOperationHeight,alignment: .leading) } }
        } else { Text("分类已变化，请返回列表重新选择。") }
    }
    @ViewBuilder private var accountContent: some View {
        Button("← 返回列表") { model.back() }.frame(minHeight: ledgerOperationHeight)
        if let account = model.accounts.first(where: { ledgerText($0,"id") == model.selectedAccountID }) {
            Text(ledgerText(account,"name")).font(.headline); Text("类型：" + ledgerText(account,"accountType"))
            let known = account["openingKnown"] == .bool(true)
            let pendingValues: [ConnorJSONValue] = { if case .array(let values)? = model.summary["pendingAccountIds"] { return values }; return [] }()
            if pendingValues.contains(.string(ledgerText(account,"id"))) { Text("账户期初或依赖尚未齐备，余额暂不可用。") }
            else if case .object(let balances)? = model.summary[known ? "balances" : "unknownOpeningMovements"] { Text((known ? "账面余额：" : "已录入变动：") + ledgerMoney(ledgerText(balances,ledgerText(account,"id")),model.currency) + " " + model.currency).font(.title3) } else { Text("账面余额读取中。") }
            if account["openingKnown"] != .bool(true) { Text("期初未知，已录入变动不代表余额，也不计入已知资产小计。") }
            if case .number(let count)? = model.summary["pendingTransactionCount"], count > 0 { Text("存在待核对流水，余额覆盖不完整。") }
            if ledgerText(account,"id") != (model.selectedBookID ?? "") + "_receivable" {
                let archived = account["archived"] == .bool(true)
                if !archived { Button("核对余额") { model.form = "reconcile"; model.detailActive = true }.frame(minHeight: ledgerOperationHeight); Button("调整余额") { model.form = "adjust"; model.detailActive = true }.frame(minHeight: ledgerOperationHeight) }
                if !archived && !known { Button("补录期初") { model.form = "opening"; model.detailActive = true }.frame(minHeight: ledgerOperationHeight) }
                Text("归档保留历史流水与余额，新的记账不能再选择该账户。")
                Button(archived ? "重新启用账户" : "归档账户") {
                    let owner = model.dataScope; let book = model.selectedBookID ?? ""; let id = ledgerText(account,"id"); let revision = ledgerText(account,"revisionId"); let request = UUID().uuidString
                    Task { guard model.runtime.contextStamp == owner, model.selectedBookID == book else { return }; if await model.perform({ service in guard service.store.contextStamp == owner else { throw AccountLedgerError.invalid("账号已切换。") }; try service.setAccountArchived(bookID: book,accountID: id,archived: !archived,expectedRevision: revision,requestID: request) }), model.selectedBookID == book, model.selectedAccountID == id { model.showAccount(id) } }
                }.disabled(model.saving).frame(minHeight: ledgerOperationHeight)
            }
            ForEach(Array(model.reports.filter { ledgerText($0,"kind") == "reconciliation" && ledgerText($0,"accountId") == ledgerText(account,"id") }.sorted { ledgerText($0,"businessDate") + ledgerText($0,"recordedAt") > ledgerText($1,"businessDate") + ledgerText($1,"recordedAt") }.prefix(5)),id: \.ledgerID) { report in Text("核对 " + ledgerText(report,"businessDate") + " · " + ledgerReconciliationStatus(report) + " · 记录 " + ledgerText(report,"id")) }
            Text("来源记录：" + ledgerText(account,"id")).textSelection(.enabled)
        } else { Text("账户已变化，请返回列表重新选择。") }
    }
    @ViewBuilder private var conflictContent: some View {
        Button("← 返回列表") { model.back() }.frame(minHeight: ledgerOperationHeight)
        if let conflict = model.conflicts.first(where: { $0.ledgerConflictKey == model.selectedConflictKey }) {
            let owner = model.dataScope; let book = model.selectedBookID
            Text(ledgerText(conflict,"collection") + " · " + ledgerText(conflict,"id")).font(.headline)
            Text("本机：" + ledgerJSON(conflict["local"])).font(.caption.monospaced()).textSelection(.enabled)
            Text("云端：" + (conflict["deleted"] == .bool(true) ? "已删除 · " : "") + ledgerJSON(conflict["remote"])).font(.caption.monospaced()).textSelection(.enabled)
            Button("保留本机版本") { pendingResolution = LedgerResolutionChoice(scope: owner,bookID: book,conflict: conflict,keepLocal: true) }.frame(minHeight: ledgerOperationHeight).disabled(model.saving || conflict["deleted"] == .bool(true))
            Button("采用云端版本") { pendingResolution = LedgerResolutionChoice(scope: owner,bookID: book,conflict: conflict,keepLocal: false) }.frame(minHeight: ledgerOperationHeight).disabled(model.saving)
        } else { Text("同步版本已变化，请返回列表重新选择。") }
    }
}
@MainActor private struct AccountLedgerFormView: View {
    @Bindable var model: AccountLedgerFeatureModel
    let kind: String
    private let owner: String
    @State private var name = "个人账本"
    @State private var currency = "CNY"
    @State private var zone = "Asia/Shanghai"
    @State private var accountType = "asset"
    @State private var transactionKind = "expense"
    @State private var amount = ""
    @State private var date = ""
    @State private var note = ""
    @State private var from = ""
    @State private var to = ""
    @State private var original = ""
    @State private var request = UUID().uuidString
    init(model: AccountLedgerFeatureModel, kind: String) { self.model = model; self.kind = kind; self.owner = model.runtime.contextStamp; _name = State(initialValue: kind == "book" ? "个人账本" : ""); _date = State(initialValue: ledgerToday(zone: ledgerText(model.selectedBook,"timeZone").isEmpty ? "Asia/Shanghai" : ledgerText(model.selectedBook,"timeZone"))) }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(kind == "book" ? "给这本账起个名字" : kind == "account" ? "新增资金账户" : "记一笔").font(.title2)
            if model.selectedBookID != nil { Button("← 返回") { model.back() }.frame(minHeight: ledgerOperationHeight) }
            if kind == "book" || kind == "account" { TextField("名称", text: $name).frame(minHeight: ledgerOperationHeight).font(.system(size: 14)) }
            if kind == "book" {
                Picker("记账币种", selection: $currency) { ForEach(["CNY", "USD", "HKD", "EUR", "JPY"], id: \.self) { Text($0) } }.frame(minHeight: ledgerOperationHeight).font(.system(size: 14)); TextField("账本时区", text: $zone).frame(minHeight: ledgerOperationHeight).font(.system(size: 14))
            } else if kind == "account" {
                Picker("类型", selection: $accountType) { Text("资产").tag("asset"); Text("负债").tag("liability") }.frame(minHeight: ledgerOperationHeight).font(.system(size: 14)); TextField("期初余额（留空表示未知；负债欠款填正数）", text: $amount).frame(minHeight: ledgerOperationHeight).font(.system(size: 14)); TextField("开通日期 yyyy-MM-dd", text: $date).frame(minHeight: ledgerOperationHeight).font(.system(size: 14))
            } else {
                Picker("类型", selection: $transactionKind) { Text("支出").tag("expense"); Text("收入").tag("income"); Text("转账").tag("transfer"); Text("还款").tag("repayment"); Text("退款").tag("refund") }.frame(minHeight: ledgerOperationHeight).font(.system(size: 14))
                TextField("金额（" + model.currency + "）", text: $amount).frame(minHeight: ledgerOperationHeight).font(.system(size: 14)); TextField("日期 yyyy-MM-dd", text: $date).frame(minHeight: ledgerOperationHeight).font(.system(size: 14)); TextField("备注", text: $note).frame(minHeight: ledgerOperationHeight).font(.system(size: 14))
                Picker("资金来源 / 贷方", selection: $from) { Text("请选择").tag(""); ForEach(model.accounts.filter { $0["archived"] != .bool(true) }, id: \.ledgerID) { Text(ledgerText($0, "name")).tag(ledgerText($0, "id")) } }.frame(minHeight: ledgerOperationHeight).font(.system(size: 14))
                Picker("资金去向 / 借方", selection: $to) { Text("请选择").tag(""); ForEach(model.accounts.filter { $0["archived"] != .bool(true) }, id: \.ledgerID) { Text(ledgerText($0, "name")).tag(ledgerText($0, "id")) } }.frame(minHeight: ledgerOperationHeight).font(.system(size: 14))
                if transactionKind == "refund" { TextField("原消费记录ID", text: $original).frame(minHeight: ledgerOperationHeight).font(.system(size: 14)) }
            }
            if let error = model.errorMessage { Text(error).foregroundStyle(.red) }
            Button(model.saving ? "保存中…" : "保存") { save() }.disabled(model.saving).frame(minHeight: ledgerOperationHeight)
        }.textFieldStyle(.roundedBorder)
    }
    private func save() {
        let name = name; let currency = currency; let zone = zone; let request = request; let type = accountType; let date = date; let amount = amount; let bookID = model.selectedBookID ?? ""; let bookCurrency = model.currency; let transactionKind = transactionKind; let from = from; let to = to; let note = note; let original = original; let kind = kind; let owner = owner
        Task {
            guard model.runtime.contextStamp == owner, (model.selectedBookID ?? "") == bookID else { model.errorMessage = "账号或账本已变化，请重新打开表单核对。"; return }
            if kind == "book" {
                if await model.createBook(name: name, currency: currency, zone: zone, request: request) { model.open("总览") }; return
            }
            let success = await model.perform { service in
                guard service.store.contextStamp == owner else { throw AccountLedgerError.invalid("账号已切换。") }
                if kind == "account" { let opening: String?; if amount.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { opening = nil } else { opening = try AccountLedgerContract.parseBalance(amount.trimmingCharacters(in: .whitespacesAndNewlines), currency: bookCurrency) }; try service.createAccount(bookID: bookID, name: name, type: type, openingMinor: opening, date: date, requestID: request) }
                else { try service.record(bookID: bookID, kind: transactionKind, amount: amount, from: from, to: to, date: date, note: note, requestID: request, originalID: original.isEmpty ? nil : original) }
            }
            if success { model.open(kind == "account" ? "账户" : "流水") }
        }
    }
}

private func ledgerReconciliationStatus(_ value: [String: ConnorJSONValue]) -> String {
    switch ledgerText(value,"status") { case "matched": return "当时账面一致"; case "difference": return "当时存在差额"; case "opening_unknown": return "期初未知，已记录对账单余额"; default: return "依赖待核对" }
}
@MainActor private struct AccountLedgerReconciliationView: View {
    @Bindable var model: AccountLedgerFeatureModel
    let accountID: String
    private let owner: String
    private let bookID: String
    @State private var date: String
    @State private var amount = ""
    @State private var note = ""
    @State private var preview: [String: ConnorJSONValue] = [:]
    @State private var busy = false
    @State private var request = UUID().uuidString
    init(model: AccountLedgerFeatureModel, accountID: String) { self.model = model; self.accountID = accountID; self.owner = model.runtime.contextStamp; self.bookID = model.selectedBookID ?? ""; _date = State(initialValue: ledgerToday(zone: ledgerText(model.selectedBook,"timeZone"))) }
    var body: some View {
        VStack(alignment: .leading,spacing: 12) {
            Text("核对余额").font(.title2)
            Button("← 返回账户") { model.form = ""; model.detailActive = true }.frame(minHeight: ledgerOperationHeight)
            TextField("对账单截止日期（含当日）",text: $date).frame(minHeight: ledgerOperationHeight).font(.system(size: 14)); TextField("对账单余额（负债欠款填负数，可为零）",text: $amount).frame(minHeight: ledgerOperationHeight).font(.system(size: 14)); TextField("对账单或核对来源",text: $note).frame(minHeight: ledgerOperationHeight).font(.system(size: 14))
            Text("只保存核对依据、余额与差额，不改动历史流水；处理差额需要单独调整。")
            if !preview.isEmpty { Text(ledgerReconciliationStatus(preview)); Text("已录入变动：" + ledgerMoney(ledgerText(preview,"movementMinor"),model.currency)); if preview["differenceMinor"] != .null { Text("差额：" + ledgerMoney(ledgerText(preview,"differenceMinor"),model.currency)) } }
            if let error = model.errorMessage { Text(error).foregroundStyle(.red) }
            Button("预览核对") { run(save: false) }.disabled(busy || model.saving).frame(minHeight: ledgerOperationHeight)
            Button("保存核对记录") { run(save: true) }.disabled(busy || model.saving || preview.isEmpty).frame(minHeight: ledgerOperationHeight)
        }.textFieldStyle(.roundedBorder).onChange(of: amount) { _, _ in preview = [:] }.onChange(of: date) { _, _ in preview = [:] }
    }
    private func run(save: Bool) {
        let date = date; let amount = amount.trimmingCharacters(in: .whitespacesAndNewlines); let note = note; let basis = ledgerText(preview,"basis"); let currency = model.currency; let request = request
        let service = model.runtime.service; let owner = owner; let bookID = bookID; let accountID = accountID
        guard !busy, model.runtime.contextStamp == owner, model.selectedBookID == bookID else { return }; busy = true
        Task {
            defer { busy = false }
            do {
                let result = try await Task.detached { () -> [String: ConnorJSONValue] in
                    return try service.store.inContext(expected: owner) {
                        guard service.store.contextStamp == owner else { throw AccountLedgerError.invalid("账号已切换。") }
                        let observed = try AccountLedgerContract.parseBalance(amount,currency: currency)
                        if save { return try service.reconcile(bookID: bookID,accountID: accountID,date: date,observedMinor: observed,expectedBasis: basis,note: note,requestID: request) }
                        return try service.reconciliationPreview(bookID: bookID,accountID: accountID,date: date,observedMinor: observed)
                }
                }.value
                guard model.runtime.contextStamp == owner, model.selectedBookID == bookID, model.selectedAccountID == accountID, model.form == "reconcile" else { return }
                if save { model.form = ""; model.showAccount(accountID) } else if self.date == date, self.amount.trimmingCharacters(in: .whitespacesAndNewlines) == amount { preview = result; model.errorMessage = nil }
            } catch { if model.runtime.contextStamp == owner, model.selectedBookID == bookID { model.errorMessage = error.localizedDescription } }
        }
    }
}

@MainActor private struct AccountLedgerBalanceAdjustmentView: View {
    @Bindable var model: AccountLedgerFeatureModel
    private let owner: String
    private let bookID: String
    private let accountID: String
    @State private var date: String
    @State private var amount = ""
    @State private var note = ""
    @State private var preview: [String: ConnorJSONValue] = [:]
    @State private var pending: [String: ConnorJSONValue]?
    @State private var busy = false
    @State private var request = UUID().uuidString
    init(model: AccountLedgerFeatureModel, accountID: String) {
        self.model = model; self.owner = model.runtime.contextStamp; self.bookID = model.selectedBookID ?? ""; self.accountID = accountID
        _date = State(initialValue: ledgerToday(zone: ledgerText(model.selectedBook,"timeZone")))
    }
    private var isCurrent: Bool { model.runtime.contextStamp == owner && model.selectedBookID == bookID && model.selectedAccountID == accountID && model.form == "adjust" && model.detailActive }
    var body: some View {
        VStack(alignment: .leading,spacing: 12) {
            Text("调整余额").font(.title2)
            Button("← 返回账户") { model.form = ""; model.detailActive = true }.frame(minHeight: ledgerOperationHeight)
            TextField("对账单截止日期（含当日）",text: $date).frame(minHeight: ledgerOperationHeight).font(.system(size: 14))
            TextField("对账单余额（负债欠款填负数，可为零）",text: $amount).frame(minHeight: ledgerOperationHeight).font(.system(size: 14))
            TextField("对账单或核对来源",text: $note).frame(minHeight: ledgerOperationHeight).font(.system(size: 14))
            Text("先预览原余额、目标和差额，再确认新增独立调整分录。期初和原流水继续保留。")
            if !preview.isEmpty {
                Text(ledgerReconciliationStatus(preview))
                if preview["ledgerMinor"] != .null { Text("原账面余额：" + ledgerMoney(ledgerText(preview,"ledgerMinor"),model.currency)) }
                Text("目标余额：" + ledgerMoney(ledgerText(preview,"observedMinor"),model.currency))
                if preview["differenceMinor"] != .null { Text("调整差额：" + ledgerMoney(ledgerText(preview,"differenceMinor"),model.currency)) }
            }
            if let error = model.errorMessage { Text(error).foregroundStyle(.red) }
            Button("预览调整") { previewBalance() }.disabled(busy || model.saving).frame(minHeight: ledgerOperationHeight)
            Button("确认调整…") { var captured = preview; captured["note"] = .string(note); pending = captured }.disabled(busy || model.saving || ledgerText(preview,"status") != "difference").frame(minHeight: ledgerOperationHeight)
        }.textFieldStyle(.roundedBorder)
        .onChange(of: amount) { _, _ in preview = [:]; pending = nil }.onChange(of: date) { _, _ in preview = [:]; pending = nil }
        .onChange(of: model.dataScope) { _, _ in pending = nil }.onDisappear { pending = nil }
        .confirmationDialog("新增余额调整？",isPresented: Binding(get: { pending != nil },set: { if !$0 { pending = nil } })) {
            if let captured = pending { Button("新增调整") { pending = nil; save(captured) } }
            Button("返回核对",role: .cancel) { pending = nil }
        } message: {
            if let captured = pending { Text("截止：" + ledgerText(captured,"businessDate") + "\n原账面余额：" + ledgerMoney(ledgerText(captured,"ledgerMinor"),model.currency) + "\n目标余额：" + ledgerMoney(ledgerText(captured,"observedMinor"),model.currency) + "\n调整差额：" + ledgerMoney(ledgerText(captured,"differenceMinor"),model.currency) + "\n依据：" + ledgerText(captured,"note") + "\n新增独立分录，保留原流水和期初。") }
        }
    }
    private func previewBalance() {
        guard isCurrent, !busy else { return }; busy = true
        let service = model.runtime.service; let date = date; let amount = amount; let currency = model.currency; let owner = owner; let bookID = bookID; let accountID = accountID
        Task { defer { busy = false }; do {
            let value = try await Task.detached { try service.store.inContext(expected: owner) { try service.reconciliationPreview(bookID: bookID,accountID: accountID,date: date,observedMinor: AccountLedgerContract.parseBalance(amount.trimmingCharacters(in: .whitespacesAndNewlines),currency: currency)) } }.value
            guard isCurrent, self.date == date, self.amount == amount else { return }; preview = value; model.errorMessage = nil
        } catch { if isCurrent { preview = [:]; model.errorMessage = error.localizedDescription } } }
    }
    private func save(_ captured: [String: ConnorJSONValue]) {
        guard isCurrent, !busy, ledgerText(captured,"status") == "difference" else { return }; busy = true
        let service = model.runtime.service; let owner = owner; let bookID = bookID; let accountID = accountID; let request = request
        Task { defer { busy = false }; do {
            try await Task.detached { try service.store.inContext(expected: owner) { try service.adjustBalance(bookID: bookID,accountID: accountID,date: ledgerText(captured,"businessDate"),observedMinor: ledgerText(captured,"observedMinor"),expectedBasis: ledgerText(captured,"basis"),note: ledgerText(captured,"note"),requestID: request) } }.value
            guard isCurrent else { return }; model.form = ""; model.showAccount(accountID)
        } catch { if isCurrent { model.errorMessage = error.localizedDescription } } }
    }
}

@MainActor private struct AccountLedgerOpeningView: View {
    @Bindable var model: AccountLedgerFeatureModel
    private let accountID: String
    private let accountName: String
    private let bookID: String
    private let owner: String
    @State private var expectedRevision: String
    @State private var amount = ""
    @State private var date: String
    @State private var request = UUID().uuidString
    init(model: AccountLedgerFeatureModel, account: [String: ConnorJSONValue]) {
        self.model = model; self.accountID = ledgerText(account,"id"); self.accountName = ledgerText(account,"name"); self.bookID = model.selectedBookID ?? ""; self.owner = model.runtime.contextStamp; _expectedRevision = State(initialValue: ledgerText(account,"revisionId"))
        let oldDate = ledgerText(account,"openingDate"); _date = State(initialValue: oldDate.isEmpty ? ledgerToday(zone: ledgerText(model.selectedBook,"timeZone")) : oldDate)
    }
    var body: some View {
        VStack(alignment: .leading,spacing: 12) {
            Text("补录期初 · " + accountName).font(.title2)
            Button("← 返回账户") { model.form = ""; model.detailActive = true }.frame(minHeight: ledgerOperationHeight)
            TextField("已核实的期初余额（可为零；负债欠款填正数）",text: $amount).frame(minHeight: ledgerOperationHeight).font(.system(size: 14)); TextField("期初日期（不得晚于已有任何流水）",text: $date).frame(minHeight: ledgerOperationHeight).font(.system(size: 14))
            Text("账户与期初分录同次保存；已确认期初保留不改写，后续差额通过独立调整处理。")
            if let error = model.errorMessage { Text(error).foregroundStyle(.red) }
            Button(model.saving ? "保存中…" : "确认期初") { save() }.disabled(model.saving).frame(minHeight: ledgerOperationHeight)
        }.textFieldStyle(.roundedBorder)
    }
    private func save() {
        let amount = amount.trimmingCharacters(in: .whitespacesAndNewlines); let date = date; let revision = expectedRevision; let request = request; let owner = owner; let bookID = bookID; let id = accountID; let currency = model.currency
        Task {
            guard model.runtime.contextStamp == owner, model.selectedBookID == bookID, model.selectedAccountID == id else { return }
            if await model.perform({ service in guard service.store.contextStamp == owner else { throw AccountLedgerError.invalid("账号已切换。") }; let n = try AccountLedgerContract.parseBalance(amount,currency: currency); try service.completeOpening(bookID: bookID,accountID: id,openingMinor: n,date: date,expectedRevision: revision,requestID: request) }), model.selectedBookID == bookID, model.selectedAccountID == id { model.form = ""; model.showAccount(id) }
        }
    }
}

@MainActor private struct AccountLedgerCategoryForm: View {
    @Bindable var model: AccountLedgerFeatureModel
    private let owner: String
    private let bookID: String
    private let categoryID: String?
    @State private var expectedRevision: String
    @State private var name: String
    @State private var categoryType: String
    @State private var busy = false
    @State private var request = UUID().uuidString
    init(model: AccountLedgerFeatureModel, category: [String: ConnorJSONValue]? = nil) {
        self.model = model; owner = model.runtime.contextStamp; bookID = model.selectedBookID ?? ""; categoryID = category.map { ledgerText($0,"id") }
        _name = State(initialValue: ledgerText(category,"name")); _categoryType = State(initialValue: ledgerText(category,"accountType").isEmpty ? "expense" : ledgerText(category,"accountType")); _expectedRevision = State(initialValue: ledgerText(category,"revisionId"))
    }
    var body: some View {
        VStack(alignment: .leading,spacing: 12) {
            Text(categoryID == nil ? "新增分类" : "重命名分类").font(.title2)
            Button("← 返回分类列表") { model.open("收支分类") }.frame(minHeight: ledgerOperationHeight)
            TextField("分类名称",text: $name).frame(minHeight: ledgerOperationHeight).font(.system(size: 14)).textFieldStyle(.roundedBorder)
            if categoryID == nil { Picker("分类类型",selection: $categoryType) { Text("支出").tag("expense"); Text("收入").tag("income") }.frame(minHeight: ledgerOperationHeight).font(.system(size: 14)) }
            else { Text(categoryType == "expense" ? "支出分类" : "收入分类") }
            if let error = model.errorMessage { Text(error).foregroundStyle(.red) }
            Button(busy ? "保存中…" : "保存分类") { save() }.frame(minHeight: ledgerOperationHeight).disabled(busy)
        }
    }
    private func save() {
        let owner = owner; let bookID = bookID; let id = categoryID; let revision = expectedRevision; let title = name; let type = categoryType; let request = request; let form = id == nil ? "category" : "category-rename"
        guard !busy else { return }; busy = true
        Task {
            defer { busy = false }
            guard model.runtime.contextStamp == owner, model.selectedBookID == bookID, model.form == form, model.selectedAccountID == id else { return }
            do {
                let service = model.runtime.service
                let value = try await Task.detached { try service.store.inContext(expected: owner) {
                    if let id { return try service.renameCategory(bookID: bookID,id: id,name: title,expectedRevision: revision,requestID: request) }
                    return try service.createCategory(bookID: bookID,name: title,categoryType: type,requestID: request)
                } }.value
                guard model.runtime.contextStamp == owner, model.selectedBookID == bookID, model.form == form, model.selectedAccountID == id else { return }
                model.showCategory(ledgerText(value,"id"))
            } catch { if model.runtime.contextStamp == owner, model.selectedBookID == bookID { model.errorMessage = error.localizedDescription } }
        }
    }
}

private struct LedgerCSVPickIntent: Sendable { let owner: String; let bookID: String; let delimiter: String; let request: String }
private func ledgerCSVStrings(_ value: [String: ConnorJSONValue], _ key: String) -> [String] {
    guard case let .array(items)? = value[key] else { return [] }; return items.compactMap { if case let .string(s) = $0 { return s }; return nil }
}
private func ledgerCSVRows(_ value: [String: ConnorJSONValue]) -> [[String: ConnorJSONValue]] {
    guard case let .array(items)? = value["rows"] else { return [] }; return items.compactMap { if case let .object(row) = $0 { return row }; return nil }
}
private func ledgerCSVFile(_ url: URL) throws -> String {
    let access = url.startAccessingSecurityScopedResource(); defer { if access { url.stopAccessingSecurityScopedResource() } }
    let file = try FileHandle(forReadingFrom: url); defer { try? file.close() }; var data = Data()
    while let chunk = try file.read(upToCount: 65536), !chunk.isEmpty {
        guard data.count + chunk.count <= 20 * 1024 * 1024 else { throw AccountLedgerError.invalid("文本超过 20 MiB，请分批导入。") }; data.append(chunk)
    }
    return try AccountLedgerCSV.decodeUTF8(data)
}
@MainActor private struct AccountLedgerCSVDraftForm: View {
    @Bindable var model: AccountLedgerFeatureModel
    private let owner: String
    private let bookID: String
    @State private var delimiter = ","
    @State private var choosing = false
    @State private var busy = false
    @State private var request = UUID().uuidString
    @State private var pending: LedgerCSVPickIntent?
    init(model: AccountLedgerFeatureModel) { self.model = model; owner = model.runtime.contextStamp; bookID = model.selectedBookID ?? "" }
    private var isCurrent: Bool { model.runtime.contextStamp == owner && model.selectedBookID == bookID && model.section == "导入草稿" && model.form == "csv-draft" && model.detailActive }
    var body: some View {
        VStack(alignment: .leading,spacing: 12) {
            Text("读取账单草稿").font(.title2)
            Button("← 返回导入列表") { model.back() }.frame(minHeight: ledgerOperationHeight)
            Text("选择 UTF-8 的 CSV 或分隔文本，仅保存原始行供核对，尚不产生正式流水。原文件暂不保存为附件。")
            Picker("分隔符",selection: $delimiter) { Text("逗号").tag(","); Text("分号").tag(";"); Text("制表符").tag("\t") }.frame(minHeight: ledgerOperationHeight).font(.system(size: 14))
            if let error = model.errorMessage { Text(error).foregroundStyle(.red) }
            Button(busy ? "正在生成草稿…" : "选择文件并生成草稿") { guard isCurrent else { return }; pending = LedgerCSVPickIntent(owner: owner,bookID: bookID,delimiter: delimiter,request: request); choosing = true }.disabled(busy || choosing || model.saving).frame(minHeight: ledgerOperationHeight)
        }.fileImporter(isPresented: $choosing,allowedContentTypes: [.commaSeparatedText,.tabSeparatedText,.plainText]) { result in
            let intent = pending; pending = nil
            guard let intent, isCurrent, !busy else { return }
            switch result {
            case .failure(let error): model.errorMessage = error.localizedDescription
            case .success(let url):
                busy = true; let service = model.runtime.service
                Task { defer { busy = false }; do {
                    let draft = try await Task.detached { try service.store.inContext(expected: intent.owner) { let content = try ledgerCSVFile(url); return try service.stageCSVDraft(bookID: intent.bookID,sourceName: url.lastPathComponent,content: content,delimiter: intent.delimiter,requestID: intent.request) } }.value
                    guard isCurrent else { return }; model.showDraft(ledgerText(draft,"id"))
                } catch { if isCurrent { model.errorMessage = error.localizedDescription } } }
            }
        }.onDisappear { pending = nil }
    }
}
@MainActor private struct AccountLedgerCSVDraftDetail: View {
    @Bindable var model: AccountLedgerFeatureModel
    private let owner: String
    private let bookID: String
    private let id: String
    @State private var mappingOpen = false
    @State private var offset = 0
    @State private var retry = 0
    @State private var generation = 0
    @State private var loading = true
    @State private var preview: [String: ConnorJSONValue] = [:]
    @State private var selectedRow: [String: ConnorJSONValue]?
    init(model: AccountLedgerFeatureModel,id: String) { self.model = model; self.id = id; owner = model.runtime.contextStamp; bookID = model.selectedBookID ?? "" }
    private var isCurrent: Bool { model.runtime.contextStamp == owner && model.selectedBookID == bookID && model.selectedDraftID == id && model.section == "导入草稿" && model.form.isEmpty && model.detailActive }
    private var draft: [String: ConnorJSONValue] { if case let .object(value)? = preview["draft"] { return value }; return [:] }
    private var reloadKey: String { String(model.dataRevision) + "|" + String(offset) + "|" + String(retry) }
    var body: some View {
        VStack(alignment: .leading,spacing: 12) {
            if mappingOpen { AccountLedgerCSVMappingView(model: model,draft: draft,onBack: { mappingOpen = false }).id(ledgerText(draft,"revisionId")) }
            else if let row = selectedRow { rawRow(row) }
            else {
                Text(ledgerText(draft,"sourceName").isEmpty ? "导入草稿" : ledgerText(draft,"sourceName")).font(.title2)
                Button("← 返回导入列表") { model.back() }.frame(minHeight: ledgerOperationHeight)
                if loading { Text("正在读取草稿…") }
                if let error = model.errorMessage { Text(error).foregroundStyle(.red); Button("重新读取") { retry += 1 }.frame(minHeight: ledgerOperationHeight) }
                if !loading && !preview.isEmpty {
                    Text("已收到 " + ledgerJSON(preview["receivedRowCount"]) + " / " + ledgerJSON(draft["rowCount"]) + " 行 · 格式错误 " + ledgerJSON(preview["errorRowCount"]) + " 行")
                    Text(preview["readyForMapping"] == .bool(true) ? "原始行已齐备，可继续核对。" : "草稿尚未齐备或存在版本冲突，请等待同步或先核对版本。")
                    Text("草稿尚未产生正式流水；后续仍需映射字段、资金账户并确认入账。原件尚未保存为附件。")
                    Text("文本摘要：" + ledgerText(draft,"textSha256")).textSelection(.enabled); Text("来源记录：" + id).textSelection(.enabled)
                    Button("映射字段与账户") { mappingOpen = true }.frame(minHeight: ledgerOperationHeight)
                    ForEach(ledgerCSVRows(preview),id: \.ledgerID) { row in
                        let first = ledgerCSVStrings(row,"cells").prefix(3).map { String($0.prefix(64)) + ($0.count > 64 ? "…" : "") }.joined(separator: " · ")
                        Button { selectedRow = row } label: { Text("第 " + ledgerJSON(row["startLine"]) + " 行" + (row["parseError"] == nil ? "" : " · 列数不符") + " · " + first).frame(maxWidth: .infinity,minHeight: ledgerOperationHeight,alignment: .leading) }
                    }
                    if offset > 0 { Button("上一页") { offset = max(0,offset - 100) }.frame(minHeight: ledgerOperationHeight) }
                    if preview["hasMore"] == .bool(true) { Button("下一页") { offset += 100 }.frame(minHeight: ledgerOperationHeight) }
                }
            }
        }.task(id: reloadKey) { await load() }.onDisappear { generation &+= 1 }
    }
    @ViewBuilder private func rawRow(_ row: [String: ConnorJSONValue]) -> some View {
        Text("原始第 " + ledgerJSON(row["startLine"]) + " 行").font(.title2)
        Button("← 返回草稿") { selectedRow = nil }.frame(minHeight: ledgerOperationHeight)
        if row["parseError"] != nil { Text("该行列数与表头不符，已保留原始单元格；预览不生成流水。") }
        let headers = ledgerCSVStrings(draft,"headers"); let cells = ledgerCSVStrings(row,"cells")
        ForEach(Array(cells.enumerated()),id: \.offset) { index, cell in Text("第 " + String(index + 1) + " 列 · " + (index < headers.count ? headers[index] : "额外列")); Text(cell).textSelection(.enabled) }
        Text("来源记录：" + ledgerText(row,"id")).textSelection(.enabled)
    }
    private func load() async {
        guard isCurrent else { return }; generation &+= 1; let expected = generation; loading = true; selectedRow = nil
        defer { if generation == expected { loading = false } }
        let service = model.runtime.service; let owner = owner; let bookID = bookID; let id = id; let offset = offset
        do {
            let value = try await Task.detached { try service.store.inContext(expected: owner) { try service.importDraftPreview(bookID: bookID,id: id,offset: offset,limit: 100) } }.value
            guard !Task.isCancelled, generation == expected, isCurrent else { return }; preview = value; model.errorMessage = nil
        } catch { if generation == expected, isCurrent { preview = [:]; model.errorMessage = error.localizedDescription } }
    }
}

