import SwiftUI

@MainActor enum AccountLedgerBatchUI {
    static func counts(_ root: [String: ConnorJSONValue]) -> String { guard case let .object(c)? = root["counts"] else { return "" }; return "新增 " + String(AccountLedgerReviewUI.integer(c,"new")) + " · 关联 " + String(AccountLedgerReviewUI.integer(c,"linked")) + " · 跳过 " + String(AccountLedgerReviewUI.integer(c,"skip")) }
    static func decision(_ status: String) -> String { switch status { case "new": return "本批新增"; case "linked": return "关联既有流水"; case "skip": return "已跳过"; default: return status } }
}
@MainActor struct AccountLedgerCSVBatchDetailView: View {
    typealias Record = [String: ConnorJSONValue]
    @Bindable var model: AccountLedgerFeatureModel
    let id: String
    private let owner: String
    private let book: String
    @State private var snapshot: Record = [:]
    @State private var selected: Record?
    @State private var raw: Record?
    @State private var offset = 0
    @State private var generation = 0
    @State private var busy = false
    @State private var failure: String?
    @State private var withdrawalID: String?
    @State private var withdrawalOperation = false
    @State private var withdrawalTarget: Bool?
    init(model: AccountLedgerFeatureModel, id: String) { self.model = model; self.id = id; owner = model.runtime.contextStamp; book = model.selectedBookID ?? "" }
    #if os(macOS)
    private let height: CGFloat = 40
    #else
    private let height: CGFloat = 48
    #endif
    private func text(_ v: Record, _ key: String) -> String { AccountLedgerReviewUI.text(v,key) }
    private func object(_ v: Record, _ key: String) -> Record? { if case let .object(o)? = v[key] { return o }; return nil }
    private func rows(_ v: Record, _ key: String = "rows") -> [Record] { AccountLedgerReviewUI.rows(v,key) }
    private var current: Bool { model.runtime.contextStamp == owner && model.selectedBookID == book && model.selectedBatchID == id && model.section == "导入草稿" && model.form.isEmpty && model.detailActive }
    private var root: Record { object(snapshot,"batch") ?? [:] }
    private func back() { guard current else { return }; generation &+= 1; busy = false; failure = nil; if selected != nil { selected = nil; raw = nil } else { model.back() } }
    var body: some View {
        VStack(alignment: .leading,spacing: 12) {
            if withdrawalOperation {
                let operationID = withdrawalID ?? id; let target = withdrawalTarget
                AccountLedgerCSVWithdrawalOperationView(model: model,id: operationID,parentID: id,active: target,isCurrent: { current && withdrawalOperation && (withdrawalID ?? id) == operationID && withdrawalTarget == target },onBack: { generation &+= 1; withdrawalOperation = false; if withdrawalID == nil { busy = false; Task { await load(offset) } } },onSaved: { saved in if current { generation &+= 1; withdrawalOperation = false; withdrawalID = saved; model.reload() } }).id(owner + "|" + book + "|" + operationID + "|" + (target == nil ? "withdraw" : target == true ? "active" : "cancelled"))
            } else if let wid = withdrawalID {
                AccountLedgerCSVWithdrawalDetailView(model: model,id: wid,parentID: id,isCurrent: { current && withdrawalID == wid && !withdrawalOperation },onBack: { generation &+= 1; busy = false; withdrawalID = nil; Task { await load(offset) } },onState: { target in if current { generation &+= 1; withdrawalTarget = target; withdrawalOperation = true } }).id(owner + "|" + book + "|" + wid)
            } else if let selected { rowDetail(selected) }
            else {
                Button("← 返回导入列表") { back() }.frame(minHeight: height)
                Text("正式入账批次").font(.title2)
                Button("重新读取批次") { Task { await load(offset) } }.frame(minHeight: height).disabled(busy)
                if busy { Text("正在读取批次与当前流水…") }
                else if !snapshot.isEmpty {
                    Text(AccountLedgerReviewUI.time(text(root,"recordedAt")) + " · 设备记录的入账时间"); Text(text(root,"sourceName")); Text("当时决定：" + AccountLedgerBatchUI.counts(root))
                    Text("当时创建 " + String(AccountLedgerReviewUI.integer(snapshot,"createdTransactionCount")) + " 条 · 当前有效创建 " + String(AccountLedgerReviewUI.integer(snapshot,"includedCreatedTransactionCount")) + " 条")
                    Text(snapshot["complete"] == .bool(true) ? "本次读取时正式资料与账务依赖完整。当前有效数量包含全部已录入日期，更正或撤销以当前流水为准。" : "正式成员、绑定、流水或账务依赖尚未齐备或有争议，本批新增暂不计入统计。")
                    Text("已收到成员 " + String(AccountLedgerReviewUI.integer(snapshot,"receivedRowCount")) + " / " + String(AccountLedgerReviewUI.integer(snapshot,"totalRowCount")) + " · 尚缺 " + String(AccountLedgerReviewUI.integer(snapshot,"missingRowCount")))
                    Text("当前已整额冲销创建 " + String(AccountLedgerReviewUI.integer(snapshot,"compensatedCreatedTransactionCount")) + " 条；原流水仍保留")
                    Button("预览整批撤回…") { if current { generation &+= 1; withdrawalID = nil; withdrawalTarget = nil; withdrawalOperation = true } }.frame(minHeight: height)
                    let withdrawals = rows(snapshot,"withdrawals")
                    ForEach(withdrawals.indices,id: \.self) { i in let related = withdrawals[i]; let withdrawal = object(related,"batch") ?? [:]; Button("查看撤回 · " + (text(withdrawal,"state") == "cancelled" ? "已取消" : related["financiallyActive"] == .bool(true) ? "当前生效" : "待资料或核对") + " · " + text(withdrawal,"reason")) { if current { generation &+= 1; withdrawalID = text(withdrawal,"id") } }.frame(minHeight: height) }
                    if snapshot["draftVersionAvailable"] == .bool(true) { Button("查看所引用的原始草稿") { guard current else { return }; model.showDraft(text(root,"draftId")) }.frame(minHeight: height) } else { Text("所引用的原始草稿版本不在当前记录中；正式成员与来源引用继续保留。") }
                    if snapshot["reviewVersionAvailable"] == .bool(true) { Button("查看当时的核对快照") { guard current else { return }; model.showReview(text(root,"reviewId")) }.frame(minHeight: height) } else { Text("所引用的核对快照版本不在当前记录中。") }
                    let packets = rows(snapshot)
                    ForEach(packets.indices,id: \.self) { i in let packet = packets[i]; let member = object(packet,"member") ?? [:]; Button { guard current else { return }; generation &+= 1; selected = packet; raw = nil; failure = nil } label: { Text("第 " + String(AccountLedgerReviewUI.integer(member,"rowIndex")) + " 条 · " + AccountLedgerBatchUI.decision(text(member,"status")) + " · " + text(member,"decisionNote")).frame(maxWidth: .infinity,minHeight: height,alignment: .leading) } }
                    if offset > 0 { Button("上一页") { Task { await load(max(0,offset - 100)) } }.frame(minHeight: height) }
                    if snapshot["hasMore"] == .bool(true) { Button("下一页") { Task { await load(offset + 100) } }.frame(minHeight: height) }
                    ForEach(["id","reviewId","reviewRevisionId","draftId","draftRevisionId","commitBasis","manifestDigest"],id: \.self) { key in Text(title(key) + "：" + text(root,key)).textSelection(.enabled) }
                }
            }
            if let failure { Text(failure).foregroundStyle(.red) }
        }.font(.system(size: 14)).task { await load(0) }.onChange(of: model.dataRevision) { _,_ in if !withdrawalOperation && withdrawalID == nil { generation &+= 1; busy = false; selected = nil; raw = nil; Task { await load(offset) } } }.onChange(of: id) { _,_ in generation &+= 1; busy = false; selected = nil; raw = nil; withdrawalOperation = false; withdrawalID = nil; withdrawalTarget = nil; Task { await load(0) } }.onDisappear { generation &+= 1 }
    }
    @ViewBuilder private func rowDetail(_ packet: Record) -> some View {
        let member = object(packet,"member") ?? [:]; let currency = text(snapshot,"currency")
        Button("← 返回正式批次") { back() }.frame(minHeight: height)
        Text("正式批次第 " + String(AccountLedgerReviewUI.integer(member,"rowIndex")) + " 条").font(.title2); Text(AccountLedgerBatchUI.decision(text(member,"status"))); Text(text(member,"decisionNote")).textSelection(.enabled)
        if let proposal = object(member,"proposal") { Text("当时拟记账：" + text(proposal,"kind") + " · " + text(proposal,"businessDate") + " · " + ledgerMoney(text(proposal,"amountMinor"),currency) + " " + currency); Text("贷方：" + text(proposal,"fromAccountId") + " · 借方：" + text(proposal,"toAccountId")); Text(text(proposal,"note")).textSelection(.enabled) }
        if text(member,"status") == "new" { Text(packet["originMatches"] == .bool(true) ? "当前目标保留本批初始来源。" : "当前目标尚不可用或来源标识不匹配，请等待资料或核对版本。") }
        if text(member,"status") == "linked" { Text(packet["linkedRevisionCurrent"] == .bool(true) ? "关联目标仍为当时核对的版本。" : "关联目标当前版本已变化或尚未到达；本批关联不会新增或撤销它的金额。") }
        if let transaction = object(packet,"transaction") { Text("读取时当前版本：" + text(transaction,"revisionId") + " · " + (transaction["voided"] == .bool(true) ? "已撤销" : "未撤销")) }
        ForEach(["id","transactionId","initialRevisionId","bindingId","sourceId","sourceRevisionId"],id: \.self) { key in Text(title(key) + "：" + text(member,key)).textSelection(.enabled) }
        Button("读取当时原始行版本") { Task { await readRaw(member) } }.frame(minHeight: height).disabled(busy)
        if !text(member,"transactionId").isEmpty { Button("重新读取目标当前流水") { guard current else { return }; model.showTransaction(text(member,"transactionId")) }.frame(minHeight: height) }
        if let raw { Text("原始第 " + String(AccountLedgerReviewUI.integer(raw,"startLine")) + " 行"); if case let .array(cells)? = raw["cells"] { ForEach(cells.indices,id: \.self) { i in Text("第 " + String(i+1) + " 列"); if case let .string(value) = cells[i] { Text(value).textSelection(.enabled) } } } }
    }
    private func title(_ key: String) -> String { switch key { case "id": return "来源记录"; case "reviewId": return "核对快照"; case "reviewRevisionId": return "核对时版本"; case "draftId": return "原始草稿"; case "draftRevisionId": return "原始版本"; case "commitBasis": return "入账依据"; case "manifestDigest": return "正式成员摘要"; case "transactionId": return "目标流水"; case "initialRevisionId": return "初始关联版本"; case "bindingId": return "文件行绑定"; case "sourceId": return "原始行"; case "sourceRevisionId": return "原始行版本"; default: return key } }
    private func load(_ next: Int) async {
        guard current, !busy else { return }; generation &+= 1; let expected = generation; busy = true; failure = nil; selected = nil; raw = nil; defer { if generation == expected { busy = false } }
        let service = model.runtime.service; let owner = owner; let book = book; let id = id
        do { let value = try await Task.detached { try service.store.inContext(expected: owner) { try service.csvBatchPreview(bookID: book,id: id,offset: next,limit: 100) } }.value; guard !Task.isCancelled, current, generation == expected else { return }; snapshot = value; offset = next }
        catch { if current, generation == expected { snapshot = [:]; failure = error.localizedDescription } }
    }
    private func readRaw(_ member: Record) async {
        guard current, !busy else { return }; generation &+= 1; let expected = generation; busy = true; failure = nil; defer { if generation == expected { busy = false } }
        let service = model.runtime.service; let owner = owner; let book = book; let sourceID = text(member,"sourceId"); let revision = text(member,"sourceRevisionId")
        do { let value = try await Task.detached { try service.store.inContext(expected: owner) {
            let current = try service.store.get(collection: "finance_sources",id: sourceID); let source: Record
            if let current, AccountLedgerContract.text(current,"revisionId") == revision { source = current } else { guard let found = try service.store.history(collection: "finance_sources",id: sourceID).first(where: { AccountLedgerContract.text($0,"revisionId") == revision }) else { throw AccountLedgerError.invalid("该原始版本尚未到达；初始决定和引用继续保留。") }; source = found }
            guard AccountLedgerContract.text(source,"bookId") == book, AccountLedgerContract.text(source,"kind") == "csv_row", source["startLine"] == member["startLine"] else { throw AccountLedgerError.invalid("原始版本与本批引用不匹配。") }; return source
        } }.value; guard !Task.isCancelled, current, generation == expected else { return }; raw = value }
        catch { if current, generation == expected { failure = error.localizedDescription } }
    }
}
