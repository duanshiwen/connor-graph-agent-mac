import SwiftUI

@MainActor struct AccountLedgerCSVCommitView: View {
    typealias Record = [String: ConnorJSONValue]
    @Bindable var model: AccountLedgerFeatureModel
    let reviewID: String
    let onBack: () -> Void
    let onRow: (Record) -> Void
    private let owner: String
    private let book: String
    @State private var snapshot: Record = [:]
    @State private var offset = 0
    @State private var generation = 0
    @State private var busy = false
    @State private var failure: String?
    init(model: AccountLedgerFeatureModel, reviewID: String, onBack: @escaping () -> Void, onRow: @escaping (Record) -> Void) { self.model = model; self.reviewID = reviewID; self.onBack = onBack; self.onRow = onRow; owner = model.runtime.contextStamp; book = model.selectedBookID ?? "" }
    #if os(macOS)
    private let height: CGFloat = 40
    #else
    private let height: CGFloat = 48
    #endif
    private func text(_ v: Record, _ k: String) -> String { AccountLedgerReviewUI.text(v,k) }
    private func amount(_ v: Record, _ k: String) -> String { let currency = text(snapshot,"currency"); return ledgerMoney(text(v,k),currency) + " " + currency }
    private var current: Bool { model.runtime.contextStamp == owner && model.selectedBookID == book && model.selectedReviewID == reviewID && model.section == "导入草稿" && model.form.isEmpty && model.detailActive }
    private func block(_ code: String) -> String { switch code { case "review_incomplete": return "核对快照未齐备或有版本争议"; case "stale_basis": return "来源或账务依据已变化，请重新核对"; case "source_unavailable": return "原始来源暂不可用"; case "review_content_changed": return "核对内容与原始映射不一致"; case "unresolved_rows": return "仍有未处理的待核对或错误行"; case "linked_transaction_changed": return "关联流水的版本、日期或金额已变化"; case "linked_dependency_pending": return "关联流水依赖未齐备或有争议"; case "new_dependency_pending": return "候选新增的账户、期初或调整链待核对"; case "file_row_already_bound": return "该文件行已有关联或入账来源，请查看原批次"; default: return code } }
    var body: some View {
        VStack(alignment: .leading,spacing: 12) {
            Button("← 返回核对快照") { generation &+= 1; busy = false; onBack() }.frame(minHeight: height)
            Text("入账影响预览 · 尚未入账").font(.title2)
            Text("口径：全部已录入日期，包含未来日期；仅含有效、无争议的流水。未知期初账户继续显示已录入变动。")
            Button("重新读取影响") { Task { await load(offset) } }.frame(minHeight: height).disabled(busy)
            if busy { Text("正在重新校验来源与账务…") }
            else if !snapshot.isEmpty {
                Text(AccountLedgerReviewUI.counts(snapshot))
                if snapshot["readyForCommit"] == .bool(true) { impacts }
                else { Text("当前仍有以下事项待处理，暂不能进入入账确认。"); if case let .array(codes)? = snapshot["blockingReasons"] { ForEach(codes.indices,id: \.self) { i in if case let .string(code) = codes[i] { Text(block(code)) } } } }
                Text("核对行（尚未正式入账）").font(.headline)
                let rows = AccountLedgerReviewUI.rows(snapshot)
                ForEach(rows.indices,id: \.self) { i in let row = rows[i]; Button { generation &+= 1; onRow(row) } label: { Text("第 " + String(AccountLedgerReviewUI.integer(row,"rowIndex")) + " 条 · " + AccountLedgerReviewUI.action(text(row,"decision")) + " · " + text(row,"decisionNote")).frame(maxWidth: .infinity,minHeight: height,alignment: .leading) } }
                if offset > 0 { Button("上一页") { Task { await load(max(0,offset - 100)) } }.frame(minHeight: height) }
                if snapshot["hasMore"] == .bool(true) { Button("下一页") { Task { await load(offset + 100) } }.frame(minHeight: height) }
                Text("重复核对范围：人工决定与同日同额提示。")
                Text("预览依据：" + text(snapshot,"basis")).textSelection(.enabled)
            }
            if let failure { Text(failure).foregroundStyle(.red) }
        }.font(.system(size: 14)).task { await load(0) }.onChange(of: model.dataRevision) { _,_ in generation &+= 1; busy = false; Task { await load(offset) } }.onDisappear { generation &+= 1 }
    }
    @ViewBuilder private var impacts: some View {
        Text("本次读取时来源、决定和依赖已通过校验。以下只展示预计影响。")
        if case let .object(impact)? = snapshot["impact"] {
            Text("预计净消费变动：" + amount(impact,"expenseDeltaMinor")); Text("预计收入变动：" + amount(impact,"incomeDeltaMinor")); Text("预计结余变动：" + amount(impact,"surplusDeltaMinor")); Text("预计资产净变动：" + amount(impact,"netAssetsDeltaMinor"))
        }
        let rows = AccountLedgerReviewUI.rows(snapshot,"accountImpacts")
        ForEach(rows.indices,id: \.self) { i in let row = rows[i]; let measure = text(row,"measure") == "book_balance" ? "账面余额" : text(row,"measure") == "recorded_movement" ? "已录入变动" : "累计分录"; Text(text(row,"name")).font(.headline); Text(measure + "：" + amount(row,"beforeMinor") + " → " + amount(row,"afterMinor") + " · 预计变动 " + amount(row,"deltaMinor")); Text("账户：" + text(row,"accountId")).textSelection(.enabled) }
    }
    private func load(_ next: Int) async {
        guard current, !busy else { return }; generation &+= 1; let expected = generation; busy = true; failure = nil
        defer { if generation == expected { busy = false } }
        let service = model.runtime.service; let owner = owner; let book = book; let id = reviewID
        do { let value = try await Task.detached { try service.store.inContext(expected: owner) { try service.previewCSVCommit(bookID: book,reviewID: id,offset: next,limit: 100) } }.value
            guard !Task.isCancelled, current, generation == expected else { return }; snapshot = value; offset = next
        } catch { if current, generation == expected { snapshot = [:]; failure = error.localizedDescription } }
    }
}
