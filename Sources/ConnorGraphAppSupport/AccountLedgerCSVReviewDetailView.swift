import Foundation
import SwiftUI

@MainActor enum AccountLedgerReviewUI {
    typealias Record = [String: ConnorJSONValue]
    static func text(_ v: Record, _ k: String) -> String { AccountLedgerContract.text(v,k) }
    nonisolated static func rows(_ v: Record, _ k: String = "rows") -> [Record] { guard case let .array(a)? = v[k] else { return [] }; return a.compactMap { if case let .object(o) = $0 { return o }; return nil } }
    static func integer(_ v: Record, _ k: String) -> Int { AccountLedgerImportDraft.integer(v,k) ?? 0 }
    static func action(_ s: String) -> String { switch s { case "include": return "保留新增"; case "skip": return "跳过"; case "link": return "关联已有流水"; default: return "待处理" } }
    static func counts(_ root: Record) -> String { guard case let .object(c)? = root["counts"] else { return "" }; return ["new","linked","skip","review","error"].map { ["new":"新增","linked":"关联","skip":"跳过","review":"待核对","error":"错误"][$0,default: $0] + " " + String(integer(c,$0)) }.joined(separator: " · ") }
    static func time(_ value: String) -> String { let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime,.withFractionalSeconds]; guard let date = f.date(from: value) else { return value.isEmpty ? "保存时间未知" : value }; let display = DateFormatter(); display.dateStyle = .medium; display.timeStyle = .short; return display.string(from: date) }
    static func transaction(_ v: Record, currency: String) -> String { let sum = rows(v,"entries").reduce(Decimal.zero) { result,e in guard let n = Decimal(string: text(e,"amountMinor")), n > 0 else { return result }; return result + n }; return text(v,"businessDate") + " · " + text(v,"kind") + " · " + currency + " " + ledgerMoney(NSDecimalNumber(decimal: sum).stringValue,currency) + " · " + text(v,"note") + (v["voided"] == .bool(true) ? " · 已撤销" : "") }
}

@MainActor struct AccountLedgerCSVReviewDetailView: View {
    typealias Record = [String: ConnorJSONValue]
    @Bindable var model: AccountLedgerFeatureModel
    let id: String
    private let owner: String
    private let book: String
    @State private var snapshot: Record = [:]
    @State private var impactOpen = false
    @State private var identityOpen = false
    @State private var selected: Record?
    @State private var evidence: Record?
    @State private var evidenceTitle = ""
    @State private var edit: Record?
    @State private var busy = false
    @State private var generation = 0
    @State private var failure: String?
    init(model: AccountLedgerFeatureModel, id: String) { self.model = model; self.id = id; owner = model.runtime.contextStamp; book = model.selectedBookID ?? "" }
    #if os(macOS)
    private let height: CGFloat = 40
    #else
    private let height: CGFloat = 48
    #endif
    private func text(_ v: Record, _ k: String) -> String { AccountLedgerReviewUI.text(v,k) }
    private func integer(_ v: Record, _ k: String) -> Int { AccountLedgerReviewUI.integer(v,k) }
    private var current: Bool { model.runtime.contextStamp == owner && model.selectedBookID == book && model.selectedReviewID == id && model.section == "导入草稿" && model.form.isEmpty && model.detailActive }
    private var root: Record { if case let .object(r)? = snapshot["review"] { return r }; return [:] }
    var body: some View {
        VStack(alignment: .leading,spacing: 12) {
            if identityOpen { AccountLedgerCSVIdentityMappingView(model: model,root: root,onBack: { identityOpen = false }).id(owner + "|" + book + "|" + id) }
            else if impactOpen { AccountLedgerCSVCommitView(model: model,reviewID: id,onBack: { impactOpen = false },onRow: { row in selected = row; impactOpen = false }) }
            else if let edit, case let .object(draft)? = edit["draft"] {
                AccountLedgerCSVMappingView(model: model,draft: draft,initial: edit,originReviewID: id) { self.edit = nil; Task { await load(0) } }
            } else {
                Button("← 返回") { back() }.frame(minHeight: height)
                if let evidence { evidenceView(evidence) }
                else if let selected { rowView(selected) }
                else { listView }
                if busy { Text("正在读取…") }
                if let failure { Text(failure).foregroundStyle(.red) }
            }
        }.font(.system(size: 14)).task { await load(0) }.onChange(of: model.dataRevision) { _,_ in if edit == nil { generation &+= 1; busy = false; selected = nil; evidence = nil; Task { await load(0) } } }.onDisappear { generation &+= 1 }
    }
    @ViewBuilder private var listView: some View {
        Text("已保存的核对快照 · 决定历史").font(.title2)
        Text(AccountLedgerReviewUI.time(text(root,"recordedAt"))); Text(AccountLedgerReviewUI.counts(root))
        Text("本次读取时：" + (snapshot["complete"] == .bool(true) ? "核对行完整" : "核对行未齐备或有争议") + " · " + (snapshot["isCurrentBasis"] == .bool(true) ? "依据仍一致" : "依据已变化，旧决定仅供查看"))
        Text(text(snapshot,"staleReason"))
        Button("刷新快照") { Task { await load(integer(snapshot,"offset")) } }.frame(minHeight: height).disabled(busy)
        Button("继续核对并另存新快照") { Task { await prepare(false) } }.frame(minHeight: height).disabled(busy || snapshot["complete"] != .bool(true) || snapshot["isCurrentBasis"] != .bool(true))
        Button("查看入账影响（不入账）") { impactOpen = true }.frame(minHeight: height).disabled(busy || root.isEmpty)
        Button("核对交易号与来源（不入账）") { identityOpen = true }.frame(minHeight: height).disabled(busy || root.isEmpty)
        Button("重新映射（不沿用旧决定）") { Task { await prepare(true) } }.frame(minHeight: height).disabled(busy || root.isEmpty)
        let values = AccountLedgerReviewUI.rows(snapshot)
        ForEach(values.indices,id: \.self) { i in let row = values[i]; Button { selected = row } label: { Text("第 " + String(integer(row,"rowIndex")) + " 条 · " + AccountLedgerReviewUI.action(text(row,"decision")) + " · " + text(row,"status")).frame(maxWidth: .infinity,minHeight: height,alignment: .leading) } }
        if integer(snapshot,"offset") > 0 { Button("上一页") { Task { await load(max(0,integer(snapshot,"offset") - 100)) } }.frame(minHeight: height).disabled(busy) }
        if snapshot["hasMore"] == .bool(true) { Button("下一页") { Task { await load(integer(snapshot,"offset") + 100) } }.frame(minHeight: height).disabled(busy) }
        Text("快照：" + text(root,"id")).textSelection(.enabled); Text("核对摘要：" + text(root,"reviewDigest")).textSelection(.enabled)
    }
    @ViewBuilder private func rowView(_ row: Record) -> some View {
        Text("第 " + String(integer(row,"rowIndex")) + " 条 · " + AccountLedgerReviewUI.action(text(row,"decision"))).font(.title2)
        Text("原预览：" + text(row,"baseStatus") + " · " + text(row,"baseReason")); Text(text(row,"decisionNote")).textSelection(.enabled)
        if case let .object(p)? = row["proposal"] { Text(text(p,"businessDate") + " · " + model.currency + " " + ledgerMoney(text(p,"amountMinor"),model.currency)); Text(text(p,"note")).textSelection(.enabled) }
        Button("查看核对时的原始行版本") { Task { await readEvidence(row,false) } }.frame(minHeight: height).disabled(busy)
        if !text(row,"linkedTransactionId").isEmpty { Text("关联流水：" + text(row,"linkedTransactionId") + " · 核对时版本：" + text(row,"linkedRevisionId")).textSelection(.enabled); Button("查看关联流水的当前版本") { Task { await readEvidence(row,true) } }.frame(minHeight: height).disabled(busy) }
    }
    @ViewBuilder private func evidenceView(_ value: Record) -> some View {
        Text(evidenceTitle).font(.headline)
        if text(value,"kind") == "csv_row", let cells = try? AccountLedgerImportDraft.strings(value,"cells") { Text("原文件第 " + String(integer(value,"startLine")) + " 行"); ForEach(cells.indices,id: \.self) { i in Text("第 " + String(i + 1) + " 列"); Text(cells[i]).textSelection(.enabled) } }
        else { Text(AccountLedgerReviewUI.transaction(value,currency: model.currency)).textSelection(.enabled) }
        Text("记录：" + text(value,"id") + " · 版本：" + text(value,"revisionId")).textSelection(.enabled)
    }
    private func back() { generation &+= 1; busy = false; failure = nil; if evidence != nil { evidence = nil } else if selected != nil { selected = nil } else { model.back() } }
    private func load(_ offset: Int) async {
        guard current, !busy else { return }; generation &+= 1; let expected = generation; busy = true
        defer { if generation == expected { busy = false } }
        let service = model.runtime.service; let owner = owner; let book = book; let id = id
        do { let value = try await Task.detached { try service.store.inContext(expected: owner) { try service.csvReviewPreview(bookID: book,id: id,offset: offset,limit: 100) } }.value
            guard !Task.isCancelled, current, generation == expected else { return }; snapshot = value; selected = nil; evidence = nil; failure = nil
        } catch { if current, generation == expected { failure = error.localizedDescription } }
    }
    private func prepare(_ remap: Bool) async {
        guard current, !busy else { return }; generation &+= 1; let expected = generation; busy = true
        defer { if generation == expected { busy = false } }
        let service = model.runtime.service; let owner = owner; let book = book; let id = id; let root = root
        do { let value = try await Task.detached { try service.store.inContext(expected: owner) { () throws -> Record in
            if !remap { return try service.prepareCSVReviewEdit(bookID: book,id: id,expectedRevisionID: AccountLedgerContract.text(root,"revisionId")) }
            guard let draft = try service.store.get(collection: "finance_batches",id: AccountLedgerContract.text(root,"draftId")), AccountLedgerContract.text(draft,"bookId") == book, AccountLedgerContract.text(draft,"kind") == "csv_draft" else { throw AccountLedgerError.invalid("原始草稿尚未到达。") }
            return ["draft": .object(draft)]
        } }.value
            guard !Task.isCancelled, current, generation == expected else { return }; edit = value; failure = nil
        } catch { if current, generation == expected { failure = error.localizedDescription } }
    }
    private func readEvidence(_ row: Record, _ linked: Bool) async {
        guard current, !busy else { return }; generation &+= 1; let expected = generation; busy = true
        defer { if generation == expected { busy = false } }
        let service = model.runtime.service; let owner = owner; let book = book; let target = text(row,linked ? "linkedTransactionId" : "sourceId"); let revision = text(row,"sourceRevisionId")
        do { let value = try await Task.detached { try service.store.inContext(expected: owner) { () throws -> Record in
            let collection = linked ? "finance_transactions" : "finance_sources"; let latest = try service.store.get(collection: collection,id: target)
            let value = linked ? latest : (AccountLedgerContract.text(latest ?? [:],"revisionId") == revision ? latest : try service.store.history(collection: collection,id: target).first { AccountLedgerContract.text($0,"revisionId") == revision })
            guard let value, AccountLedgerContract.text(value,"bookId") == book else { throw AccountLedgerError.invalid("当前设备尚无此版本，等待同步后再查看。") }; return value
        } }.value
            guard !Task.isCancelled, current, generation == expected else { return }; evidence = value; evidenceTitle = linked ? "关联流水当前版本（可能已变化）" : "核对时的原始来源版本"; failure = nil
        } catch { if current, generation == expected { failure = error.localizedDescription } }
    }
}
