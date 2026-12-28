import Foundation
import SwiftUI
private enum OccurrenceUI {
    typealias Record = [String: ConnorJSONValue]
    #if os(macOS)
    static let height: CGFloat = 40
    #else
    static let height: CGFloat = 48
    #endif
    static func text(_ v: Record?,_ k: String) -> String { AccountLedgerContract.text(v ?? [:],k) }
    static func object(_ v: Record,_ k: String) -> Record? { if case let .object(r)? = v[k] { return r }; return nil }
    static func rows(_ v: Record,_ k: String) -> [Record] { AccountLedgerReviewUI.rows(v,k) }
}
@MainActor struct AccountLedgerOccurrenceView: View {
    @Bindable var model: AccountLedgerFeatureModel
    let schedule: String
    let date: String
    private let owner: String
    private let book: String
    @State private var snapshot: OccurrenceUI.Record = [:]
    @State private var transactions: [OccurrenceUI.Record] = []
    @State private var draft: [OccurrenceUI.Record] = []
    @State private var reason = ""
    @State private var amount = ""
    @State private var search = ""
    @State private var selected = ""
    @State private var offset = 0
    @State private var generation = 0
    @State private var dirty = false
    @State private var posting = false
    @State private var failure: String?
    @State private var pending: OccurrenceUI.Record?
    @State private var requests: [String: String] = [:]
    init(model: AccountLedgerFeatureModel,schedule: String,date: String) { self.model = model; self.schedule = schedule; self.date = date; owner = model.runtime.contextStamp; book = model.selectedBookID ?? "" }
    private var current: Bool { model.runtime.contextStamp == owner && model.selectedBookID == book && model.selectedScheduleID == schedule && model.selectedOccurrenceDate == date && model.section == "周期计划" && model.detailActive && model.form.isEmpty }
    private var plan: OccurrenceUI.Record { OccurrenceUI.object(snapshot,"plan") ?? [:] }
    private var currency: String { OccurrenceUI.text(plan,"currency") }
    private var candidates: [OccurrenceUI.Record] { let kind = OccurrenceUI.text(plan,"scheduleType") == "repayment" ? "repayment" : "expense"; return transactions.filter { OccurrenceUI.text($0,"kind") == kind && $0["voided"] != .bool(true) && (search.isEmpty || OccurrenceUI.text($0,"id").contains(search) || OccurrenceUI.text($0,"note").localizedCaseInsensitiveContains(search) || OccurrenceUI.text($0,"businessDate").contains(search)) }.sorted { OccurrenceUI.text($0,"businessDate") == OccurrenceUI.text($1,"businessDate") ? OccurrenceUI.text($0,"id") < OccurrenceUI.text($1,"id") : OccurrenceUI.text($0,"businessDate") > OccurrenceUI.text($1,"businessDate") } }
    var body: some View {
        VStack(alignment: .leading,spacing: 12) {
            Button { model.back() } label: { Text("← 返回周期日历").frame(minHeight: OccurrenceUI.height) }
            Text("核对本期 · " + date).font(.title2); Text(OccurrenceUI.text(plan,"name"))
            if !snapshot.isEmpty { Text("原定日期：" + date + " · " + (OccurrenceUI.text(snapshot,"decisionState") == "matched" ? "已明确关联" : OccurrenceUI.text(snapshot,"decisionState") == "skipped" ? "本期已跳过" : "尚待核对")); Text("预计金额：" + ledgerMoney(OccurrenceUI.text(snapshot,"expectedMinor"),currency) + " " + currency); if case let .string(value)? = snapshot["associatedMinor"] { Text("当前关联：" + ledgerMoney(value,currency) + " " + currency) } else { Text("当前关联：待核对") } }
            Text("关联只核对已录入流水，不产生付款或资金分录。跳过、取消跳过、解除关联均保留历史；状态不代表服务已退订或欠款已还清。")
            if snapshot["needsReview"] == .bool(true) { Text("当前依据需要重新核对：" + (snapshot["blockingReasons"].map { String(describing: $0) } ?? "")) }
            ForEach(Array(OccurrenceUI.rows(snapshot,"rows").enumerated()),id: \.offset) { _,r in Text("原定 " + date + " → 实际 " + (OccurrenceUI.object(r,"transaction").map { OccurrenceUI.text($0,"businessDate") } ?? "来源未到达") + " · " + OccurrenceUI.text(r,"transactionId") + " · 来源版本 " + OccurrenceUI.text(r,"transactionRevisionId")) }
            TextField("本次核对说明",text: $reason).textFieldStyle(.roundedBorder).frame(minHeight: OccurrenceUI.height).onChange(of: reason) { _,_ in dirty = true }
            Text("本次关联草稿").font(.headline)
            if draft.isEmpty { Text("暂无来源；清空草稿尚未保存。解除已有关联请选择下面的明确操作。") }
            ForEach(Array(draft.enumerated()),id: \.offset) { index,r in VStack(alignment: .leading) { Text(OccurrenceUI.text(r,"transactionId") + " · " + ledgerMoney(OccurrenceUI.text(r,"amountMinor"),currency) + " " + currency + " · " + OccurrenceUI.text(r,"transactionRevisionId")); Button { draft.removeAll { OccurrenceUI.text($0,"transactionId") == OccurrenceUI.text(r,"transactionId") }; dirty = true } label: { Text("从草稿移除此来源").frame(minHeight: OccurrenceUI.height) } } }
            TextField("查找实际流水：备注、ID或日期",text: $search).textFieldStyle(.roundedBorder).frame(minHeight: OccurrenceUI.height).onChange(of: search) { _,_ in offset = 0; selected = "" }
            Picker("选择实际流水",selection: $selected) { Text("请选择").tag(""); ForEach(Array(candidates.dropFirst(offset).prefix(20).enumerated()),id: \.offset) { _,r in Text(OccurrenceUI.text(r,"businessDate") + " · " + OccurrenceUI.text(r,"note") + " · " + OccurrenceUI.text(r,"id")).tag(OccurrenceUI.text(r,"id")) } }.frame(minHeight: OccurrenceUI.height)
            Text("共 \(candidates.count) 笔候选，每页20笔；保存时重新核对完整准入、退款净额和其他期间分配。")
            if offset > 0 { Button { offset = max(0,offset - 20); selected = "" } label: { Text("上一页流水").frame(minHeight: OccurrenceUI.height) } }
            if offset + 20 < candidates.count { Button { offset += 20; selected = "" } label: { Text("下一页流水").frame(minHeight: OccurrenceUI.height) } }
            TextField("本次分配金额（" + currency + "，明确正数）",text: $amount).textFieldStyle(.roundedBorder).frame(minHeight: OccurrenceUI.height).onChange(of: amount) { _,_ in dirty = true }
            Button { addSource() } label: { Text("加入 / 更新关联草稿").frame(minHeight: OccurrenceUI.height) }.disabled(plan.isEmpty)
            Button { prepare("matched",links: draft) } label: { Text("保存关联草稿").frame(minHeight: OccurrenceUI.height) }.disabled(plan.isEmpty)
            Button { prepare("skipped",links: []) } label: { Text("跳过本期并解除本期关联").frame(minHeight: OccurrenceUI.height) }.disabled(plan.isEmpty)
            Button { prepare("pending",links: []) } label: { Text("取消跳过 / 解除关联，恢复待核对").frame(minHeight: OccurrenceUI.height) }.disabled(plan.isEmpty)
            Button { dirty = false; reason = ""; amount = ""; selected = ""; Task { await load(discard: true) } } label: { Text("放弃草稿并重新读取").frame(minHeight: OccurrenceUI.height) }
            if let failure { Text(failure).foregroundStyle(.red) }
        }.disabled(posting).font(.system(size: 14)).task(id: model.dataRevision) { await load() }.onDisappear { generation &+= 1; pending = nil }
        .confirmationDialog("保存本期核对？",isPresented: Binding(get: { pending != nil },set: { if !$0 { pending = nil } })) { if let c = pending { Button("确认保存") { Task { await save(c) } } }; Button("返回",role: .cancel) {} } message: { Text("原定：" + date + "。目标：" + OccurrenceUI.text(pending,"state") + "。只保存核对元数据；跳过或恢复待核对会解除本期已有来源关联。") }
    }
    private func load(discard: Bool = false) async {
        guard current, !posting else { return }; generation &+= 1; let expected = generation; let service = model.runtime.service; let owner = owner; let book = book; let schedule = schedule; let date = date
        do { let data = try await Task.detached { try service.store.inContext(expected: owner) { try service.store.transaction { (try service.scheduleOccurrence(bookID: book,scheduleID: schedule,date: date),try service.store.list(collection: "finance_transactions",bookID: book)) } } }.value; guard !Task.isCancelled, current, generation == expected else { return }; transactions = data.1; if snapshot.isEmpty || !dirty || discard { snapshot = data.0; draft = OccurrenceUI.rows(OccurrenceUI.object(data.0,"occurrence") ?? [:],"links"); failure = nil; if discard { dirty = false } } else { failure = "账本有更新，未保存草稿已保留；保存会重新核对当前版本。" } } catch { if current, generation == expected { failure = error.localizedDescription } }
    }
    private func addSource() {
        do { guard let tx = candidates.first(where: { OccurrenceUI.text($0,"id") == selected }) else { throw AccountLedgerError.invalid("请先选择实际流水。") }; let minor = try AccountLedgerContract.parseAmount(amount.trimmingCharacters(in: .whitespacesAndNewlines),currency: currency); let value = try AccountLedgerContract.minor(minor); guard value > 0 else { throw AccountLedgerError.invalid("分配金额须为正数。") }; var next = draft.filter { OccurrenceUI.text($0,"transactionId") != selected }; guard next.count < 100 else { throw AccountLedgerError.invalid("一期最多关联100笔流水。") }; next.append(["transactionId": .string(selected),"transactionRevisionId": tx["revisionId"] ?? .null,"amountMinor": .string(minor)]); draft = next; dirty = true; failure = nil } catch { failure = error.localizedDescription }
    }
    private func prepare(_ state: String,links: [OccurrenceUI.Record]) {
        guard current, !posting, !plan.isEmpty else { return }; guard !reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { failure = "请写明本次核对说明。"; return }; guard state != "matched" || !links.isEmpty else { failure = "请先加入实际来源。"; return }; pending = ["state": .string(state),"reason": .string(reason),"links": .array(links.map(ConnorJSONValue.object)),"expectedPlanRevisionId": plan["revisionId"] ?? .null,"expectedOccurrenceRevisionId": OccurrenceUI.object(snapshot,"occurrence")?["revisionId"] ?? .string("")]
    }
    private func save(_ command: OccurrenceUI.Record) async {
        guard current, !posting, case let .array(links)? = command["links"] else { return }; let expected = generation; let service = model.runtime.service; let owner = owner; let book = book; let schedule = schedule; let date = date
        do { let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]; let identity = try encoder.encode(command).base64EncodedString(); let request = requests[identity] ?? UUID().uuidString; requests[identity] = request; pending = nil; posting = true
            _ = try await Task.detached { try service.store.inContext(expected: owner) { try service.setScheduleOccurrence(bookID: book,scheduleID: schedule,date: date,state: OccurrenceUI.text(command,"state"),reason: OccurrenceUI.text(command,"reason"),links: links,expectedPlanRevisionID: OccurrenceUI.text(command,"expectedPlanRevisionId"),expectedOccurrenceRevisionID: OccurrenceUI.text(command,"expectedOccurrenceRevisionId"),requestID: request) } }.value; guard !Task.isCancelled, current, generation == expected else { posting = false; return }; posting = false; dirty = false; reason = ""; model.reload(); await load(discard: true)
        } catch { posting = false; if current, generation == expected { failure = error.localizedDescription } }
    }
}
