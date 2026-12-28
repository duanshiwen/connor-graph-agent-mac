import Foundation
import SwiftUI

@MainActor enum AccountLedgerIdentityMappingUI {
    static func status(_ value: String) -> String { switch value { case "unbound": return "尚未关联"; case "bound": return "已知同一笔业务"; case "skip": return "原决定跳过"; case "error": return "来源无效"; default: return "待核对" } }
    static func reason(_ value: String) -> String { switch value {
        case "identity_unbound": return "当前未找到来源关联。"; case "same_external_identity": return "来源身份、资金账户与金额一致。"; case "same_external_identity_date_variant": return "来源身份与资金内容一致，但账单日期与已有流水日期不同。"
        case "review_member_missing": return "核对成员尚未齐备。"; case "review_skipped": return "沿用原快照的跳过决定。"; case "financial_review_error": return "原资金核对仍有错误或缺少候选。"; case "source_unavailable": return "原始行或交易号列不可用。"; case "external_identity_invalid": return "交易号为空、含控制字符或不符合原文身份要求。"
        case "identity_link_target_mismatch": return "这份身份与原明确关联决定指向不同流水。"; case "identity_financial_mismatch": return "已有身份对应的类型、金额或资金账户不一致。"; case "duplicate_identity_in_file": return "本文件多行使用同一个尚未关联的交易身份，请先核对重复行。"
        case "identity_reserved": return "身份仍被历史来源占用。"; case "identity_changed": return "关联流水后来已更正。"; case "identity_voided": return "关联流水已撤销。"; case "identity_compensated": return "关联流水已被整批撤回冲销。"; case "identity_collision": return "身份键与现有来源不一致。"; default: return "来源、账本或关联流水有争议，或资料尚未齐备。"
    } }
}
@MainActor struct AccountLedgerCSVIdentityMappingView: View {
    typealias Record = [String: ConnorJSONValue]
    @Bindable var model: AccountLedgerFeatureModel
    let root: Record
    let onBack: () -> Void
    private let owner: String
    private let book: String
    private let originPlanID: String?
    @State private var platform = ""
    @State private var sourceAccount = ""
    @State private var eventType = ""
    @State private var column = -1
    @State private var headers: [String] = []
    @State private var currency = ""
    @State private var packet: Record?
    @State private var mapping: Record?
    @State private var offset = 0
    @State private var busy = false
    @State private var generation = 0
    @State private var failure: String?
    @State private var savedPlan: Record?
    @State private var posting = false
    @State private var saveRequest = UUID().uuidString
    @State private var requestBasis = ""
    init(model: AccountLedgerFeatureModel, root: Record, initial: Record? = nil, originPlanID: String? = nil, onBack: @escaping () -> Void) { self.model = model; self.root = root; self.onBack = onBack; self.originPlanID = originPlanID; owner = model.runtime.contextStamp; book = model.selectedBookID ?? ""; _platform = State(initialValue: AccountLedgerContract.text(initial ?? [:],"platform")); _sourceAccount = State(initialValue: AccountLedgerContract.text(initial ?? [:],"sourceAccount")); _eventType = State(initialValue: AccountLedgerContract.text(initial ?? [:],"eventType")); _column = State(initialValue: AccountLedgerImportDraft.integer(initial ?? [:],"transactionIdColumn") ?? -1) }
    private var height: CGFloat { AccountLedgerWithdrawalUI.height }
    private func text(_ v: Record,_ k: String) -> String { AccountLedgerContract.text(v,k) }
    private var current: Bool { model.runtime.contextStamp == owner && model.selectedBookID == book && (originPlanID.map { model.selectedIdentityPlanID == $0 } ?? (model.selectedReviewID == text(root,"id"))) && model.section == "导入草稿" && model.form.isEmpty && model.detailActive }
    var body: some View {
        Group {
        if !current { Text("页面或账本已变化，请返回后重新打开。").font(.system(size: 14)) }
        else if let savedPlan { let savedID = text(savedPlan,"id"); AccountLedgerCSVIdentityPlanDetailView(model: model,id: savedID,receipt: savedPlan,onBack: { self.savedPlan = nil },onResume: { review,config in
            guard text(review,"id") == text(root,"id") else { self.savedPlan = nil; failure = "原核对引用已变化，请从当前快照重新打开。"; return }; generation &+= 1; self.savedPlan = nil; packet = nil; mapping = nil; platform = text(config,"platform"); sourceAccount = text(config,"sourceAccount"); eventType = text(config,"eventType"); column = AccountLedgerImportDraft.integer(config,"transactionIdColumn") ?? -1; saveRequest = UUID().uuidString; requestBasis = ""; offset = 0; busy = false
        },routeCurrent: { current && self.savedPlan.map { text($0,"id") } == savedID }) }
        else { ScrollView { VStack(alignment: .leading,spacing: 12) {
            Button(packet != nil ? "← 返回来源映射" : originPlanID == nil ? "← 返回核对快照" : "← 返回身份快照") { generation &+= 1; busy = false; posting = false; failure = nil; if packet != nil { packet = nil; offset = 0 } else { onBack() } }.frame(minHeight: height)
            Text("核对交易号与来源").font(.title2); Text("仅核对资料；可另存身份快照，不创建流水，也不授权入账。先保存身份快照，再查看完整身份入账影响；原核对提案不直接等于最终分类。")
            if let packet { previewView(packet) } else { formView }
            if busy { Text("正在核对…") }; if let failure { Text(failure).foregroundStyle(.red) }
        }.font(.system(size: 14)).frame(maxWidth: .infinity,alignment: .leading) } }
        }.task { await loadHeaders() }.onDisappear { generation &+= 1; busy = false; posting = false }.onChange(of: model.dataRevision) { _,_ in if !posting && savedPlan == nil { generation &+= 1; busy = false; packet = nil; Task { await loadHeaders() } } }
    }
    @ViewBuilder private var formView: some View {
        Text("从已有原始单元格提取交易号，保留前导零与原文。平台账户是来源身份，不是本机资金账户；同日同额不能据此合并。")
        Text("平台原文标识"); TextField("平台原文标识",text: $platform).frame(minHeight: height).disabled(busy)
        Text("来源平台账户原文标识"); TextField("来源平台账户原文标识",text: $sourceAccount).frame(minHeight: height).disabled(busy)
        Text("事件类型原文标识"); TextField("事件类型原文标识",text: $eventType).frame(minHeight: height).disabled(busy)
        Picker("原始交易号列",selection: $column) { Text("请选择").tag(-1); ForEach(headers.indices,id: \.self) { i in Text("第 \(i + 1) 列 · " + headers[i]).tag(i) } }.frame(minHeight: height).disabled(busy)
        Button("预览身份核对（不入账）") { let config: Record = ["platform": .string(platform),"sourceAccount": .string(sourceAccount),"eventType": .string(eventType),"transactionIdColumn": .number(Double(column))]; Task { await preview(config,0) } }.frame(minHeight: height).disabled(busy || !headers.indices.contains(column))
    }
    @ViewBuilder private func previewView(_ value: Record) -> some View {
        if case let .object(counts)? = value["identityCounts"] { Text(["unbound","bound","review","skip","error"].map { AccountLedgerIdentityMappingUI.status($0) + " " + String(AccountLedgerReviewUI.integer(counts,$0)) }.joined(separator: " · ")) }
        Text(value["isCurrentReviewBasis"] == .bool(true) ? "原核对依据在本次读取时仍相同。" : "原核对依据已变化，请返回核对快照重新预览。")
        if value["reviewComplete"] != .bool(true) { Text("核对成员尚未齐备或有争议。") }
        let rows = AccountLedgerReviewUI.rows(value)
        ForEach(rows.indices,id: \.self) { i in let row = rows[i]; Divider(); Text("第 \(AccountLedgerReviewUI.integer(row,"rowIndex")) 条 · " + AccountLedgerIdentityMappingUI.status(text(row,"status"))).font(.headline); Text(AccountLedgerIdentityMappingUI.reason(text(row,"reason")))
            if case let .object(identity)? = row["identity"] { ForEach(AccountLedgerSourceUI.fields.indices,id: \.self) { n in let field = AccountLedgerSourceUI.fields[n]; Text(field.1 + "：" + text(identity,field.0)).textSelection(.enabled) } }
            if row["amountMinor"] != nil && !currency.isEmpty { Text("账单：" + text(row,"businessDate") + " · " + ledgerMoney(text(row,"amountMinor"),currency) + " " + currency) }
            if !text(row,"transactionId").isEmpty { Text("已有流水：" + text(row,"transactionBusinessDate") + " · " + text(row,"transactionId")).textSelection(.enabled) }
        }
        if let mapping { Button("保存身份核对快照（不入账）") { Task { await save(mapping,value) } }.frame(minHeight: height).disabled(busy || value["readyForIdentityPlan"] != .bool(true)); if value["readyForIdentityPlan"] != .bool(true) { Text("核对成员、来源或依据尚不能保存，请返回处理后重新预览。") }; if offset > 0 { Button("上一页") { Task { await preview(mapping,max(0,offset - 20)) } }.frame(minHeight: height).disabled(busy) }; if value["hasMore"] == .bool(true) { Button("下一页") { Task { await preview(mapping,offset + 20) } }.frame(minHeight: height).disabled(busy) }; Button("刷新身份核对") { Task { await preview(mapping,offset) } }.frame(minHeight: height).disabled(busy) }
    }
    private func loadHeaders() async {
        guard current else { return }; generation &+= 1; let expected = generation; let service = model.runtime.service; let owner = owner; let book = book; let draftID = text(root,"draftId")
        do { let value = try await Task.detached { try service.store.inContext(expected: owner) { try service.store.transaction { () throws -> Record in guard let draft = try service.store.get(collection: "finance_batches",id: draftID), let bookValue = try service.store.get(collection: "finance_books",id: book), AccountLedgerContract.text(draft,"bookId") == book else { throw AccountLedgerError.invalid("原始草稿尚不可用。") }; return ["headers": draft["headers"] ?? .array([]),"currency": bookValue["currency"] ?? .string("")] } } }.value
            guard !Task.isCancelled, current, generation == expected else { return }; headers = try AccountLedgerImportDraft.strings(value,"headers"); currency = text(value,"currency"); failure = nil
        } catch { if current, generation == expected { failure = error.localizedDescription } }
    }
    private func preview(_ config: Record, _ start: Int) async {
        guard current, !busy else { return }; generation &+= 1; let expected = generation; busy = true; failure = nil; defer { if generation == expected { busy = false } }
        let service = model.runtime.service; let owner = owner; let book = book; let id = text(root,"id")
        do { let value = try await Task.detached { try service.store.inContext(expected: owner) { try service.previewCSVIdentityMapping(bookID: book,reviewID: id,mapping: config,offset: start,limit: 20) } }.value
            guard !Task.isCancelled, current, generation == expected else { return }; let basis = text(value,"basis"); if requestBasis != basis { saveRequest = UUID().uuidString; requestBasis = basis }; mapping = config; packet = value; offset = start
        } catch { if current, generation == expected { failure = error.localizedDescription } }
    }
    private func save(_ config: Record,_ preview: Record) async {
        guard current, !busy, preview["readyForIdentityPlan"] == .bool(true) else { return }; generation &+= 1; let expected = generation; busy = true; posting = true; failure = nil; defer { if generation == expected { busy = false; posting = false } }; let service = model.runtime.service; let owner = owner; let book = book; let id = text(root,"id"); let basis = text(preview,"basis"); let request = saveRequest
        do { let receipt = try await Task.detached { try Task.checkCancellation(); return try service.store.inContext(expected: owner) { try Task.checkCancellation(); return try service.saveCSVIdentityPlan(bookID: book,reviewID: id,mapping: config,expectedBasis: basis,requestID: request) } }.value
            guard !Task.isCancelled, current, generation == expected else { return }; savedPlan = receipt; model.reload()
        } catch { if current, generation == expected { failure = error.localizedDescription } }
    }
}
