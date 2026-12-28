import Foundation
import SwiftUI

@MainActor enum AccountLedgerIdentityPlanUI {
    typealias Record = [String: ConnorJSONValue]
    static func counts(_ value: Record, _ field: String = "identityCounts") -> String { guard case let .object(c)? = value[field] else { return "" }; return ["unbound","bound","review","skip","error"].map { AccountLedgerIdentityMappingUI.status($0) + " " + String(AccountLedgerReviewUI.integer(c,$0)) }.joined(separator: " · ") }
    static func reason(_ value: String) -> String { switch value { case "metadata_incomplete": return "清单尚未齐备或内容与保存摘要不符，请等待同步或核对版本。"; case "plan_conflict": return "账本、身份快照或成员有版本争议，请先核对版本。"; case "identity_preview_unavailable": return "原核对或来源暂不可用，已保存的证据继续保留。"; case "identity_basis_changed": return "来源身份、原核对或关联流水已变化，请重新预览并另存快照。"; default: return "本次读取时身份依据仍一致；这只是核对资料，不代表已经入账。" } }
}

@MainActor struct AccountLedgerCSVIdentityPlanDetailView: View {
    typealias Record = [String: ConnorJSONValue]
    @Bindable var model: AccountLedgerFeatureModel
    let id: String
    let receipt: Record?
    let onBack: (() -> Void)?
    let onResume: ((Record,Record) -> Void)?
    let routeCurrent: (() -> Bool)?
    private let owner: String
    private let book: String
    @State private var value: Record = [:]
    @State private var offset = 0
    @State private var currency = ""
    @State private var busy = false
    @State private var generation = 0
    @State private var failure: String?
    @State private var commitOpen = false
    @State private var editor: Record?
    @State private var editorMapping: Record?
    init(model: AccountLedgerFeatureModel,id: String,receipt: Record? = nil,onBack: (() -> Void)? = nil,onResume: ((Record,Record) -> Void)? = nil,routeCurrent: (() -> Bool)? = nil) { self.model = model; self.id = id; self.receipt = receipt; self.onBack = onBack; self.onResume = onResume; self.routeCurrent = routeCurrent; owner = model.runtime.contextStamp; book = model.selectedBookID ?? "" }
    private var height: CGFloat { AccountLedgerWithdrawalUI.height }
    private func text(_ v: Record,_ k: String) -> String { AccountLedgerContract.text(v,k) }
    private var current: Bool { model.runtime.contextStamp == owner && model.selectedBookID == book && model.section == "导入草稿" && model.detailActive && model.form.isEmpty && (routeCurrent?() ?? (model.selectedIdentityPlanID == id)) }
    private var root: Record? { if case let .object(r)? = value["plan"] { return r }; return nil }
    var body: some View {
        Group {
            if !current { Text("页面或账本已变化，请返回后重新打开。").font(.system(size: 14)) }
            else if commitOpen { AccountLedgerCSVIdentityCommitView(model: model,planID: id,onBack: { commitOpen = false; Task { await load(offset) } },routeCurrent: { current && commitOpen }).id(owner + "|" + book + "|" + id + "|commit") }
            else if let editor { AccountLedgerCSVIdentityMappingView(model: model,root: editor,initial: editorMapping,originPlanID: model.selectedIdentityPlanID,onBack: { self.editor = nil; Task { await load(offset) } }).id(owner + "|" + book + "|" + id + "|mapping") }
            else { ScrollView { VStack(alignment: .leading,spacing: 12) {
                Button("← 返回") { generation &+= 1; busy = false; if let onBack { onBack() } else { model.back() } }.frame(minHeight: height)
                Text("身份核对快照").font(.title2); Text("仅保存身份核对资料，不创建流水。原决定与原流水继续保留；这不是正式入账批次。")
                if let receipt { Text("已返回保存回执，当前清单和依据以本页读取为准。"); Text("原回执：" + text(receipt,"id") + " · " + AccountLedgerReviewUI.time(text(receipt,"recordedAt"))).textSelection(.enabled) }
                if let root { detail(root) }
                Button("刷新快照") { Task { await load(offset) } }.frame(minHeight: height).disabled(busy)
                if busy { Text("正在核对…") }; if let failure { Text(failure).foregroundStyle(.red); if receipt != nil { Text("当前计划暂不可用；原保存回执继续保留，不会据此重建快照或流水。") } }
            }.font(.system(size: 14)).frame(maxWidth: .infinity,alignment: .leading) } }
        }.task { await load(0) }.onChange(of: model.dataRevision) { _,_ in if editor == nil && !commitOpen { Task { await load(offset) } } }.onDisappear { generation &+= 1 }
    }
    @ViewBuilder private func detail(_ root: Record) -> some View {
        Text(AccountLedgerReviewUI.time(text(root,"recordedAt")) + " · 设备记录的保存时间")
        Text(value["manifestComplete"] == .bool(true) ? "保存清单完整。" : "保存清单未齐备或内容核对不通过。").font(.headline)
        Text(AccountLedgerIdentityPlanUI.reason(text(value,"staleReason"))); Text("保存时：" + AccountLedgerIdentityPlanUI.counts(value)); Text("本机已接收：" + AccountLedgerIdentityPlanUI.counts(value,"observedIdentityCounts"))
        Button("预览整批入账影响…") { generation &+= 1; busy = false; commitOpen = true }.frame(minHeight: height).disabled(busy)
        Text("逻辑行 \(AccountLedgerReviewUI.integer(value,"declaredRowCount")) · 已接收 \(AccountLedgerReviewUI.integer(value,"receivedRowCount")) · 未到达 \(AccountLedgerReviewUI.integer(value,"missingRowCount"))")
        if case let .object(mapping)? = root["identityMapping"] { Text("平台：" + text(mapping,"platform") + "\n来源账户：" + text(mapping,"sourceAccount") + "\n事件类型：" + text(mapping,"eventType") + "\n交易号列：第 \(AccountLedgerReviewUI.integer(mapping,"transactionIdColumn") + 1) 列").textSelection(.enabled); Button("重新预览并另存快照") { Task { await resume(root,mapping) } }.frame(minHeight: height).disabled(busy) }
        let members = AccountLedgerReviewUI.rows(value); ForEach(members.indices,id: \.self) { i in member(members[i]) }
        if offset > 0 { Button("上一页") { Task { await load(max(0,offset - 20)) } }.frame(minHeight: height).disabled(busy) }; if value["hasMore"] == .bool(true) { Button("下一页") { Task { await load(offset + 20) } }.frame(minHeight: height).disabled(busy) }
        Text("身份快照：" + id + "\n原核对：" + text(root,"reviewId")).textSelection(.enabled)
    }
    @ViewBuilder private func member(_ member: Record) -> some View {
        if case let .object(row)? = member["identityRow"] {
            Divider(); Text("第 \(AccountLedgerReviewUI.integer(row,"rowIndex")) 条 · 保存时" + AccountLedgerIdentityMappingUI.status(text(row,"status"))).font(.headline); Text(AccountLedgerIdentityMappingUI.reason(text(row,"reason")))
            if case let .object(identity)? = row["identity"] { ForEach(AccountLedgerSourceUI.fields.indices,id: \.self) { n in let field = AccountLedgerSourceUI.fields[n]; Text(field.1 + "：" + text(identity,field.0)).textSelection(.enabled) } }
            if row["amountMinor"] != nil && !currency.isEmpty { Text("保存时账单提案：" + text(row,"businessDate") + " · " + ledgerMoney(text(row,"amountMinor"),currency) + " " + currency) }
            if !text(row,"transactionId").isEmpty { Text("保存时已有流水：" + text(row,"transactionBusinessDate") + " · " + text(row,"transactionId")).textSelection(.enabled) }
            Text("来源：" + text(row,"sourceId") + " · 保存时来源版本：" + text(row,"sourceRevisionId")).textSelection(.enabled)
        }
    }
    private func load(_ start: Int) async {
        guard current else { return }; generation &+= 1; let expected = generation; busy = true; defer { if generation == expected { busy = false } }; let service = model.runtime.service; let owner = owner; let book = book; let id = id
        do { let packet = try await Task.detached { try service.store.inContext(expected: owner) { try service.store.transaction { () throws -> Record in let value = try service.csvIdentityPlanView(bookID: book,id: id,offset: start,limit: 20); guard let bookValue = try service.store.get(collection: "finance_books",id: book) else { throw AccountLedgerError.invalid("账本暂不可用。") }; return ["view": .object(value),"currency": bookValue["currency"] ?? .string("")] } } }.value
            guard !Task.isCancelled, current, generation == expected, case let .object(view)? = packet["view"] else { return }; value = view; offset = start; currency = text(packet,"currency"); failure = nil
        } catch { if current, generation == expected { value = [:]; failure = error.localizedDescription } }
    }
    private func resume(_ root: Record,_ mapping: Record) async {
        guard current, !busy else { return }; generation &+= 1; let expected = generation; busy = true; defer { if generation == expected { busy = false } }; let service = model.runtime.service; let owner = owner; let book = book; let reviewID = text(root,"reviewId")
        do { let original = try await Task.detached { try service.store.inContext(expected: owner) { () throws -> Record in guard let review = try service.store.get(collection: "finance_batches",id: reviewID), AccountLedgerContract.text(review,"kind") == "csv_review", AccountLedgerContract.text(review,"bookId") == book else { throw AccountLedgerError.invalid("原核对暂不可用，已保存证据继续保留。") }; return review } }.value
            guard !Task.isCancelled, current, generation == expected else { return }; if let onResume { onResume(original,mapping) } else { editorMapping = mapping; editor = original }; failure = nil
        } catch { if current, generation == expected { failure = error.localizedDescription } }
    }
}
