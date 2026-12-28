import SwiftUI

@MainActor enum AccountLedgerWithdrawalUI {
    typealias Record = [String: ConnorJSONValue]
    #if os(macOS)
    static let height: CGFloat = 40
    #else
    static let height: CGFloat = 48
    #endif
    static func text(_ r: Record, _ k: String) -> String { AccountLedgerReviewUI.text(r,k) }
    static func object(_ r: Record, _ k: String) -> Record? { if case let .object(v)? = r[k] { return v }; return nil }
    static func status(_ s: String) -> String { switch s { case "reversed": return "整额冲销"; case "already_voided": return "原流水已撤销，不再冲销"; case "linked": return "关联既有流水，金额不动"; case "skipped": return "跳过，金额不动"; case "blocked": return "需先处理"; default: return s } }
    static func block(_ s: String) -> String { switch s { case "source_batch_incomplete": return "原批次资料或账务依赖尚未完整、存在争议"; case "original_unavailable": return "原创建流水尚不可用"; case "original_edited": return "原创建已更正，不能自动整额冲销"; case "active_dependency": return "原创建仍有退款等活跃关联，请先核对"; case "withdrawal_identity_reserved": return "该原创建已有冲销来源占用，请查看已有撤回"; case "nothing_to_reverse": return "没有需要新增反向分录的创建流水"; case "state_version_conflict": return "账本或撤回根有版本争议，请先核对"; case "already_target_state": return "撤回根已是这个状态，请重新读取"; case "withdrawal_group_incomplete": return "来源、绑定、冲销或当前原流水未通过整组核对，不能重新启用"; default: return s } }
    static func counts(_ c: Record) -> String { "拟冲销 " + String(AccountLedgerReviewUI.integer(c,"reversed")) + " · 原已撤销 " + String(AccountLedgerReviewUI.integer(c,"already_voided")) + " · 关联 " + String(AccountLedgerReviewUI.integer(c,"linked")) + " · 跳过 " + String(AccountLedgerReviewUI.integer(c,"skipped")) + " · 需处理 " + String(AccountLedgerReviewUI.integer(c,"blocked")) }
    static func title(_ k: String) -> String { switch k { case "id": return "来源记录"; case "sourceBatchId": return "原正式批次"; case "sourceBatchRevisionId": return "撤回时原批次修订"; case "revisionId": return "读取时根修订"; case "manifestDigest": return "成员摘要"; case "originalTransactionId": return "原流水"; case "originalRevisionId": return "撤回时原流水修订"; case "sourceMemberId": return "原正式成员"; case "sourceMemberRevisionId": return "撤回时原成员修订"; case "bindingId": return "稳定冲销绑定"; case "initialReversalRevisionId": return "首次冲销修订"; default: return k } }
}
@MainActor struct AccountLedgerCSVWithdrawalDetailView: View {
    typealias Record = [String: ConnorJSONValue]
    @Bindable var model: AccountLedgerFeatureModel
    let id: String
    let parentID: String
    let isCurrent: () -> Bool
    let onBack: () -> Void
    let onState: (Bool) -> Void
    private let owner: String
    private let book: String
    @State private var snapshot: Record = [:]
    @State private var selected: Record?
    @State private var offset = 0
    @State private var generation = 0
    @State private var busy = false
    @State private var failure: String?
    init(model: AccountLedgerFeatureModel, id: String, parentID: String, isCurrent: @escaping () -> Bool, onBack: @escaping () -> Void, onState: @escaping (Bool) -> Void) { self.model = model; self.id = id; self.parentID = parentID; self.isCurrent = isCurrent; self.onBack = onBack; self.onState = onState; owner = model.runtime.contextStamp; book = model.selectedBookID ?? "" }
    private var height: CGFloat { AccountLedgerWithdrawalUI.height }
    private var current: Bool { model.runtime.contextStamp == owner && model.selectedBookID == book && model.selectedBatchID == parentID && model.section == "导入草稿" && model.form.isEmpty && model.detailActive && isCurrent() }
    private func text(_ r: Record, _ k: String) -> String { AccountLedgerWithdrawalUI.text(r,k) }
    private func back() { guard current else { return }; generation &+= 1; busy = false; failure = nil; if selected != nil { selected = nil } else { onBack() } }
    var body: some View {
        VStack(alignment: .leading,spacing: 12) {
            if let selected { rowDetail(selected) } else { groupDetail }
            if let failure { Text(failure).foregroundStyle(.red) }
        }.font(.system(size: 14)).task { await load(0) }.onChange(of: model.dataRevision) { _,_ in generation &+= 1; busy = false; selected = nil; Task { await load(offset) } }.onDisappear { generation &+= 1 }
    }
    @ViewBuilder private var groupDetail: some View {
        Button("← 返回原正式批次") { back() }.frame(minHeight: height); Text("撤回批次").font(.title2); Button("重新读取撤回批次") { Task { await load(offset) } }.frame(minHeight: height).disabled(busy)
        if busy { Text("正在核对撤回来源与当前账务…") }
        else if let root = AccountLedgerWithdrawalUI.object(snapshot,"batch") {
            let cancelled = text(root,"state") == "cancelled"
            Text(cancelled ? "本次撤回已取消" : snapshot["financiallyActive"] == .bool(true) ? "本组冲销当前已纳入账务" : "撤回根为启用状态，本组尚未完整生效")
            Text("根记载冲销 " + String(AccountLedgerReviewUI.integer(snapshot,"declaredReversalCount")) + " 条 · 当前纳入 " + String(AccountLedgerReviewUI.integer(snapshot,"admittedReversalCount")) + " 条 · 取消隔离 " + String(AccountLedgerReviewUI.integer(snapshot,"inactiveReversalCount")) + " 条 · 待核对 " + String(AccountLedgerReviewUI.integer(snapshot,"pendingReversalCount")) + " 条")
            Text(snapshot["manifestComplete"] == .bool(true) ? "成员清单完整；金额仍以整组当前来源证明为准" : "成员清单尚未齐备或与摘要不符")
            if snapshot["hasRootConflict"] == .bool(true) || snapshot["hasBookConflict"] == .bool(true) { Text("账本或撤回根有版本争议，需先核对") }
            Text("撤回原因：" + text(root,"reason")).textSelection(.enabled); Text("原流水、关联既有流水、原始来源和文件行身份均保留")
            Button(cancelled ? "预览重新启用这次撤回…" : "预览取消这次撤回…") { if current { onState(cancelled) } }.frame(minHeight: height)
            Text("已收到成员 " + String(AccountLedgerReviewUI.integer(snapshot,"receivedRowCount")) + " / " + String(AccountLedgerReviewUI.integer(snapshot,"totalRowCount")) + " · 尚缺 " + String(AccountLedgerReviewUI.integer(snapshot,"missingRowCount")))
            let packets = AccountLedgerReviewUI.rows(snapshot)
            ForEach(packets.indices,id: \.self) { i in let packet = packets[i]; let m = AccountLedgerWithdrawalUI.object(packet,"member") ?? [:]; Button { if current { generation &+= 1; selected = packet } } label: { Text("第 " + String(AccountLedgerReviewUI.integer(m,"rowIndex")) + " 条 · " + AccountLedgerWithdrawalUI.status(text(m,"status")) + " · " + (packet["financiallyActive"] == .bool(true) ? "当前生效" : "本行当前不计反向金额")).frame(maxWidth: .infinity,minHeight: height,alignment: .leading) } }
            if offset > 0 { Button("上一页") { Task { await load(max(0,offset - 100)) } }.frame(minHeight: height) }; if snapshot["hasMore"] == .bool(true) { Button("下一页") { Task { await load(offset + 100) } }.frame(minHeight: height) }
            ForEach(["id","sourceBatchId","sourceBatchRevisionId","revisionId","manifestDigest"],id: \.self) { k in Text(AccountLedgerWithdrawalUI.title(k) + "：" + text(root,k)).textSelection(.enabled) }
        }
    }
    @ViewBuilder private func rowDetail(_ packet: Record) -> some View {
        let m = AccountLedgerWithdrawalUI.object(packet,"member") ?? [:]
        Button("← 返回撤回批次") { back() }.frame(minHeight: height); Text("原批次第 " + String(AccountLedgerReviewUI.integer(m,"rowIndex")) + " 条 · " + AccountLedgerWithdrawalUI.status(text(m,"status"))).font(.title2)
        Text(packet["financiallyActive"] == .bool(true) ? "本行反向分录当前纳入账务" : "本行当前不计反向金额；关联或跳过没有反向分录")
        ForEach(["originalTransactionId","originalRevisionId","sourceMemberId","sourceMemberRevisionId","bindingId","initialReversalRevisionId"],id: \.self) { k in Text(AccountLedgerWithdrawalUI.title(k) + "：" + text(m,k)).textSelection(.enabled) }
        currentRecord(packet,"originalTransaction","读取时原流水"); currentRecord(packet,"reversal","读取时冲销流水")
        Text(AccountLedgerWithdrawalUI.object(packet,"binding") != nil ? "当前稳定冲销绑定已到达" : "当前没有冲销绑定；关联/跳过/原已撤销的行不会生成绑定")
    }
    @ViewBuilder private func currentRecord(_ packet: Record, _ key: String, _ title: String) -> some View {
        Text(title).font(.headline)
        if let t = AccountLedgerWithdrawalUI.object(packet,key) { Text("业务日期：" + text(t,"businessDate") + " · 当前修订：" + text(t,"revisionId")); Text(text(t,"note")).textSelection(.enabled); let entries = AccountLedgerReviewUI.rows(t,"entries"); ForEach(entries.indices,id: \.self) { i in Text(text(entries[i],"accountId") + "：" + ledgerMoney(text(entries[i],"amountMinor"),text(snapshot,"currency")) + " " + text(snapshot,"currency")) } }
        else { Text("当前记录不可用，引用继续保留") }
    }
    private func load(_ next: Int) async {
        guard current, !busy else { return }; generation &+= 1; let expected = generation; busy = true; selected = nil; failure = nil; defer { if generation == expected { busy = false } }; let service = model.runtime.service; let owner = owner; let book = book; let id = id
        do { let value = try await Task.detached { try service.store.inContext(expected: owner) { try service.csvWithdrawalView(bookID: book,id: id,offset: next,limit: 100) } }.value; guard !Task.isCancelled, current, generation == expected else { return }; snapshot = value; offset = next }
        catch { if current, generation == expected { snapshot = [:]; failure = error.localizedDescription } }
    }
}

@MainActor struct AccountLedgerCSVWithdrawalOperationView: View {
    typealias Record = [String: ConnorJSONValue]
    private struct Confirmation { let snapshot: Record; let reason: String; let request: String }
    @Bindable var model: AccountLedgerFeatureModel
    let id: String
    let parentID: String
    let active: Bool?
    let isCurrent: () -> Bool
    let onBack: () -> Void
    let onSaved: (String) -> Void
    private let owner: String
    private let book: String
    @State private var snapshot: Record = [:]
    @State private var offset = 0
    @State private var generation = 0
    @State private var busy = false
    @State private var posting = false
    @State private var failure: String?
    @State private var reason = ""
    @State private var request = UUID().uuidString
    @State private var requestBasis = ""
    @State private var requestReason = ""
    @State private var pending: Confirmation?
    init(model: AccountLedgerFeatureModel, id: String, parentID: String, active: Bool?, isCurrent: @escaping () -> Bool, onBack: @escaping () -> Void, onSaved: @escaping (String) -> Void) { self.model = model; self.id = id; self.parentID = parentID; self.active = active; self.isCurrent = isCurrent; self.onBack = onBack; self.onSaved = onSaved; owner = model.runtime.contextStamp; book = model.selectedBookID ?? "" }
    private var height: CGFloat { AccountLedgerWithdrawalUI.height }
    private var state: Bool { active != nil }
    private var title: String { state ? active == true ? "重新启用撤回预览" : "取消本次撤回预览" : "整批撤回预览" }
    private var effect: String { state ? active == true ? "重新启用这组反向分录；必须重新通过完整来源核对" : "取消这次撤回、停止本组反向分录；原导入按当前流水和完整性规则计算" : "只为本批独立创建且仍为初始版本的有效流水新增反向分录，抵消原业务日期的影响；原已撤销、关联、跳过的行不再产生金额动作" }
    private var current: Bool { model.runtime.contextStamp == owner && model.selectedBookID == book && model.selectedBatchID == parentID && model.section == "导入草稿" && model.form.isEmpty && model.detailActive && isCurrent() }
    private func text(_ r: Record, _ k: String) -> String { AccountLedgerWithdrawalUI.text(r,k) }
    private func counts(_ r: Record) -> Record { state ? AccountLedgerWithdrawalUI.object(AccountLedgerWithdrawalUI.object(r,"batch") ?? [:],"counts") ?? [:] : AccountLedgerWithdrawalUI.object(r,"counts") ?? [:] }
    private func countMessage(_ r: Record) -> String { state ? "本组根记载冲销 " + String(AccountLedgerReviewUI.integer(counts(r),"reversed")) + " 条；本次只切换根状态，不新增反向流水" : AccountLedgerWithdrawalUI.counts(counts(r)) }
    var body: some View {
        VStack(alignment: .leading,spacing: 12) {
            Button(state ? "← 返回撤回批次" : "← 返回正式批次") { if current { generation &+= 1; pending = nil; onBack() } }.frame(minHeight: height)
            Text(title).font(.title2); Text(effect); Text("保留原流水、来源和文件行绑定；未知期初仍只表示已录入变动")
            Button("重新读取预览") { Task { await load(offset) } }.frame(minHeight: height).disabled(busy || posting)
            if busy { Text("正在重新核对当前依据…") }; if posting { Text("正在保存整组操作…") }
            if !busy && !snapshot.isEmpty { operationContent }
            if let failure { Text(failure).foregroundStyle(.red) }
        }.font(.system(size: 14)).task { await load(0) }.onChange(of: model.dataRevision) { _,_ in if !posting { generation &+= 1; busy = false; pending = nil; Task { await load(offset) } } }.onDisappear { generation &+= 1; pending = nil }
        .confirmationDialog(title + "，确认保存？",isPresented: Binding(get: { pending != nil },set: { if !$0 { pending = nil } })) {
            if let value = pending { Button(state ? active == true ? "重新启用撤回" : "取消本次撤回" : "整批撤回") { Task { await post(value) } }; Button("返回预览",role: .cancel) { pending = nil } }
        } message: { if let value = pending { Text(effect + "\n" + countMessage(value.snapshot) + "\n原流水和来源继续保留。\n原因：" + value.reason) } }
    }
    @ViewBuilder private var operationContent: some View {
        Text(countMessage(snapshot)); if state { Text(snapshot["currentlyFinanciallyActive"] == .bool(true) ? "本组当前已纳入金额" : "本组当前未纳入反向金额") }
        if case let .array(codes)? = snapshot["blockingReasons"] { ForEach(codes.indices,id: \.self) { i in if case let .string(code) = codes[i] { Text(AccountLedgerWithdrawalUI.block(code)) } } }
        if !state { candidateRows }
        TextField(state ? "这次状态变更原因" : "整批撤回原因",text: $reason,axis: .vertical).textFieldStyle(.roundedBorder).frame(minHeight: height).disabled(posting)
        if snapshot[state ? "readyForStateChange" : "readyForWithdrawal"] == .bool(true) { Button(state ? active == true ? "确认重新启用…" : "确认取消本次撤回…" : "确认整批撤回…") { prepare() }.frame(minHeight: height).disabled(posting) } else { Text("当前条件尚未通过，请处理上述事项后重新预览") }
    }
    @ViewBuilder private var candidateRows: some View {
        let rows = AccountLedgerReviewUI.rows(snapshot)
        ForEach(rows.indices,id: \.self) { i in let row = rows[i]; let m = AccountLedgerWithdrawalUI.object(row,"member") ?? [:]; Text("第 " + String(AccountLedgerReviewUI.integer(m,"rowIndex")) + " 条 · " + AccountLedgerWithdrawalUI.status(text(row,"status"))); if let p = AccountLedgerWithdrawalUI.object(m,"proposal") { Text(text(p,"businessDate") + " · " + ledgerMoney(text(p,"amountMinor"),text(snapshot,"currency")) + " " + text(snapshot,"currency") + " · " + text(p,"note")) }; if case let .array(codes)? = row["blockingReasons"] { ForEach(codes.indices,id: \.self) { i in if case let .string(code) = codes[i] { Text(AccountLedgerWithdrawalUI.block(code)) } } } }
        if offset > 0 { Button("上一页") { Task { await load(max(0,offset - 100)) } }.frame(minHeight: height).disabled(posting) }; if snapshot["hasMore"] == .bool(true) { Button("下一页") { Task { await load(offset + 100) } }.frame(minHeight: height).disabled(posting) }
    }
    private func prepare() {
        guard current, !posting else { return }; guard !reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !reason.contains("\0"), reason.utf8.count <= 4096 else { failure = "请填写非空原因，最多UTF-8 4096字节"; return }; if Data(reason.utf8) != Data(requestReason.utf8) { requestReason = reason; request = UUID().uuidString }; pending = Confirmation(snapshot: snapshot,reason: reason,request: request)
    }
    private func load(_ next: Int) async {
        guard current, !busy, !posting else { return }; pending = nil; generation &+= 1; let expected = generation; busy = true; failure = nil; defer { if generation == expected { busy = false } }; let service = model.runtime.service; let owner = owner; let book = book; let id = id; let target = active
        do { let value = try await Task.detached { try service.store.inContext(expected: owner) { if let target { return try service.previewCSVWithdrawalState(bookID: book,id: id,active: target) }; return try service.previewCSVWithdrawal(bookID: book,id: id,offset: next,limit: 100) } }.value; guard !Task.isCancelled, current, generation == expected else { return }; if text(value,"basis") != requestBasis { requestBasis = text(value,"basis"); request = UUID().uuidString }; snapshot = value; offset = next }
        catch { if current, generation == expected { snapshot = [:]; failure = error.localizedDescription } }
    }
    private func post(_ value: Confirmation) async {
        guard current, !posting, value.snapshot[state ? "readyForStateChange" : "readyForWithdrawal"] == .bool(true), text(value.snapshot,"basis") == requestBasis else { return }; let expected = generation; let service = model.runtime.service; let owner = owner; let book = book; let id = id; let target = active; let basis = text(value.snapshot,"basis"); let expectedRevision = text(value.snapshot,"expectedRevisionId"); let reason = value.reason; let stable = value.request; posting = true; pending = nil; failure = nil; defer { posting = false }
        do { let receipt = try await Task.detached { try service.store.inContext(expected: owner) { if let target { return try service.setCSVWithdrawalActive(bookID: book,id: id,active: target,expectedRevisionID: expectedRevision,expectedBasis: basis,reason: reason,requestID: stable) }; return try service.withdrawCSVBatch(bookID: book,sourceID: id,expectedBasis: basis,reason: reason,requestID: stable) } }.value; guard !Task.isCancelled, current, generation == expected else { return }; onSaved(text(receipt,"id")) }
        catch { if current, generation == expected { failure = error.localizedDescription } }
    }
}
