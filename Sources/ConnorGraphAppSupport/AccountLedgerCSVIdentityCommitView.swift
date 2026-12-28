import Foundation
import SwiftUI

@MainActor struct AccountLedgerCSVIdentityCommitView: View {
    typealias Record = [String: ConnorJSONValue]
    @Bindable var model: AccountLedgerFeatureModel
    let planID: String
    let onBack: () -> Void
    let routeCurrent: (() -> Bool)?
    private let owner: String
    private let book: String
    @State private var snapshot: Record = [:]
    @State private var offset = 0
    @State private var generation = 0
    @State private var busy = false
    @State private var failure: String?
    @State private var posting = false
    @State private var pending: Record?
    @State private var request = UUID().uuidString
    @State private var requestBasis = ""
    init(model: AccountLedgerFeatureModel, planID: String, onBack: @escaping () -> Void, routeCurrent: (() -> Bool)? = nil) { self.model = model; self.planID = planID; self.onBack = onBack; self.routeCurrent = routeCurrent; owner = model.runtime.contextStamp; book = model.selectedBookID ?? "" }
    #if os(macOS)
    private let height: CGFloat = 40
    #else
    private let height: CGFloat = 48
    #endif
    private func text(_ v: Record, _ k: String) -> String { AccountLedgerReviewUI.text(v,k) }
    private func amount(_ v: Record, _ k: String) -> String { let currency = text(snapshot,"currency"); return ledgerMoney(text(v,k),currency) + " " + currency }
    private var current: Bool { model.runtime.contextStamp == owner && model.selectedBookID == book && (routeCurrent?() ?? (model.selectedIdentityPlanID == planID)) && model.section == "导入草稿" && model.form.isEmpty && model.detailActive }
    private func block(_ code: String) -> String { switch code { case "identity_plan_incomplete": return "身份快照或成员尚未完整到达"; case "identity_plan_conflict": return "身份快照、成员或账本有版本争议"; case "identity_plan_stale", "identity_plan_evidence_changed": return "身份依据与保存时不同，请重新预览并另存快照"; case "identity_preview_unavailable": return "身份来源暂不可用"; case "identity_financial_mismatch": return "同一身份的资金内容不一致，请核对原流水与账单"; case "identity_source_snapshot_unsupported": return "已有来源包含当前快照不能完整保留的字段，请先核对来源版本"; case "external_transaction_reserved": return "该外部交易身份已被流水或历史删除记录占用"; case "linked_transaction_compensated": return "拟关联流水已由整批撤回冲销"; case "financial_preview_unavailable": return "原始资金依据暂不可用"; case "review_incomplete": return "核对快照未齐备或有版本争议"; case "stale_basis": return "来源或账务依据已变化，请重新核对"; case "source_unavailable": return "原始来源暂不可用"; case "review_content_changed": return "核对内容与原始映射不一致"; case "unresolved_rows": return "仍有未处理的待核对或错误行"; case "linked_transaction_changed": return "关联流水的版本、日期或金额已变化"; case "linked_dependency_pending": return "关联流水依赖未齐备或有争议"; case "new_dependency_pending": return "候选新增的账户、期初或调整链待核对"; case "file_row_already_bound": return "该文件行已有关联或入账来源，请查看原批次"; default: return code } }
    var body: some View {
        ScrollView { VStack(alignment: .leading,spacing: 12) {
            Button("← 返回身份快照") { generation &+= 1; busy = false; onBack() }.frame(minHeight: height)
            Text("强身份入账影响").font(.title2)
            Text("口径：全部已录入日期，包含未来日期；仅含有效、无争议的流水。未知期初账户继续显示已录入变动。")
            Button("重新读取影响") { Task { await load(offset) } }.frame(minHeight: height).disabled(busy || posting)
            if posting { Text("正在保存完整批次…") }
            if busy { Text("正在重新校验来源与账务…") }
            else if !snapshot.isEmpty {
                Text("原核对：" + finalCounts(snapshot,"reviewCounts")); Text("最终整批：" + finalCounts(snapshot,"counts")).font(.headline)
                if snapshot["readyForCommit"] == .bool(true) { impacts }
                else { Text("当前仍有以下事项待处理，暂不能进入入账确认。"); if case let .array(codes)? = snapshot["blockingReasons"] { ForEach(codes.indices,id: \.self) { i in if case let .string(code) = codes[i] { Text(block(code)) } } } }
                Text("核对行（本次预览，正式结果以批次为准）").font(.headline)
                let rows = AccountLedgerReviewUI.rows(snapshot)
                ForEach(rows.indices,id: \.self) { i in rowDetails(rows[i]) }
                if offset > 0 { Button("上一页") { Task { await load(max(0,offset - 100)) } }.frame(minHeight: height) }
                if snapshot["hasMore"] == .bool(true) { Button("下一页") { Task { await load(offset + 100) } }.frame(minHeight: height) }
                Text("按账单完整交易身份核对；已知同一身份且资金一致时只关联，日期差异逐行标注。关联和跳过不新增金额，原始核对决定继续保留。")
                Text("预览依据：" + text(snapshot,"basis")).textSelection(.enabled)
            }
            if let failure { Text(failure).foregroundStyle(.red) }
        }.frame(maxWidth: .infinity,alignment: .leading) }.font(.system(size: 14)).task { await load(0) }.onChange(of: model.dataRevision) { _,_ in if !posting { generation &+= 1; busy = false; pending = nil; Task { await load(offset) } } }.onDisappear { generation &+= 1; busy = false; pending = nil }
        .confirmationDialog("确认整批强身份入账？",isPresented: Binding(get: { pending != nil },set: { if !$0 { pending = nil } })) {
            if let value = pending { Button("正式确认批次") { Task { await post(value) } }; Button("返回核对",role: .cancel) { pending = nil } }
        } message: { if let value = pending { Text(confirmationMessage(value)) } }
    }
    @ViewBuilder private var impacts: some View {
        Text("本次读取时来源、决定和依赖已通过校验。以下只展示预计影响。")
        if case let .object(impact)? = snapshot["impact"] {
            Text("预计净消费变动：" + amount(impact,"expenseDeltaMinor")); Text("预计收入变动：" + amount(impact,"incomeDeltaMinor")); Text("预计结余变动：" + amount(impact,"surplusDeltaMinor")); Text("预计资产净变动：" + amount(impact,"netAssetsDeltaMinor"))
        }
        let rows = AccountLedgerReviewUI.rows(snapshot,"accountImpacts")
        ForEach(rows.indices,id: \.self) { i in let row = rows[i]; let measure = text(row,"measure") == "book_balance" ? "账面余额" : text(row,"measure") == "recorded_movement" ? "已录入变动" : "累计分录"; Text(text(row,"name")).font(.headline); Text(measure + "：" + amount(row,"beforeMinor") + " → " + amount(row,"afterMinor") + " · 预计变动 " + amount(row,"deltaMinor")); Text("账户：" + text(row,"accountId")).textSelection(.enabled) }
        Button("正式入账…") { if current, !posting { pending = snapshot } }.frame(minHeight: height).disabled(posting)
    }
    private func finalStatus(_ value: String) -> String { switch value { case "new": return "新增"; case "linked": return "关联"; case "skip": return "跳过"; case "review": return "待核对"; case "error": return "错误"; default: return value } }
    private func finalCounts(_ value: Record,_ field: String) -> String { guard case let .object(counts)? = value[field] else { return "" }; return ["new","linked","skip","review","error"].map { finalStatus($0) + " " + String(AccountLedgerReviewUI.integer(counts,$0)) }.joined(separator: " · ") }
    @ViewBuilder private func rowDetails(_ row: Record) -> some View {
        Text("第 " + String(AccountLedgerReviewUI.integer(row,"rowIndex")) + " 条 · 原" + finalStatus(text(row,"reviewStatus")) + " → " + finalStatus(text(row,"status"))).font(.headline)
        Text(AccountLedgerIdentityMappingUI.reason(text(row,"reason")))
        if case let .object(proposal)? = row["proposal"] { Text(text(proposal,"businessDate") + " · " + amount(proposal,"amountMinor") + " · " + text(proposal,"note")) }
        if case let .object(evidence)? = row["identityEvidence"] {
            if case let .object(identity)? = evidence["identity"] { Text("平台：" + text(identity,"platform") + "\n来源账户：" + text(identity,"sourceAccount") + "\n交易号：" + text(identity,"externalTransactionId") + "\n事件：" + text(identity,"eventType")).textSelection(.enabled) }
            if evidence["dateVariant"] == .bool(true) { Text("日期差异：账单 " + text(evidence,"businessDate") + " · 已有流水 " + text(evidence,"transactionBusinessDate") + "；本行只关联。") }
        }
    }
    private func load(_ next: Int) async {
        guard current, !busy, !posting else { return }; pending = nil; generation &+= 1; let expected = generation; busy = true; failure = nil
        defer { if generation == expected { busy = false } }
        let service = model.runtime.service; let owner = owner; let book = book; let id = planID
        do { let value = try await Task.detached { try service.store.inContext(expected: owner) { try service.previewCSVIdentityCommit(bookID: book,id: id,offset: next,limit: 100) } }.value
            guard !Task.isCancelled, current, generation == expected else { return }; requestBasis = text(value,"basis"); request = model.csvIdentityCommitRequest(owner: owner,book: book,plan: id,basis: requestBasis); snapshot = value; offset = next
        } catch { if current, generation == expected { snapshot = [:]; failure = error.localizedDescription } }
    }
    private func confirmationMessage(_ value: Record) -> String {
        guard case let .object(impact)? = value["impact"], case let .object(counts)? = value["counts"] else { return "请重新读取入账影响。" }; let currency = text(value,"currency")
        var lines = ["原核对：" + finalCounts(value,"reviewCounts"),"最终整批：" + finalCounts(value,"counts")]
        for (key,title) in [("expenseDeltaMinor","预计净消费变动"),("incomeDeltaMinor","预计收入变动"),("surplusDeltaMinor","预计结余变动"),("netAssetsDeltaMinor","预计资产净变动")] { lines.append(title + "：" + ledgerMoney(text(impact,key),currency) + " " + currency) }
        lines.append("口径包含全部已录入日期；未知期初仍为已录入变动。关联既有流水不新增金额，跳过不产生分录。")
        lines.append(AccountLedgerReviewUI.integer(counts,"new") == 0 ? "本次仅保存关联、跳过和文件行身份，不创建金融流水。" : "仅新增行创建金融流水，原始核对决定继续保留。")
        return lines.joined(separator: "\n")
    }
    private func post(_ value: Record) async {
        guard current, !posting else { return }; guard value["readyForCommit"] == .bool(true), text(value,"basis") == requestBasis else { failure = "页面或入账依据已变化，请重新读取影响。"; return }
        let expected = generation; let basis = text(value,"basis"); let stable = request; let service = model.runtime.service; let owner = owner; let book = book; let id = planID
        posting = true; pending = nil; failure = nil; defer { posting = false }
        do { let receipt = try await Task.detached { try service.store.inContext(expected: owner) { try service.commitCSVIdentityPlan(bookID: book,id: id,expectedBasis: basis,requestID: stable) } }.value
            guard !Task.isCancelled, current, generation == expected else { return }; model.showBatch(text(receipt,"id"))
        } catch { if current, generation == expected { failure = error.localizedDescription } }
    }

}
