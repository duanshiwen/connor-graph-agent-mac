import SwiftUI
import Foundation

@MainActor struct AccountLedgerCSVMappingView: View {
    @Bindable var model: AccountLedgerFeatureModel
    let draft: [String: ConnorJSONValue]
    let onBack: () -> Void
    private let owner: String
    private let bookID: String
    @State private var dateColumn = -1
    @State private var amountColumn = -1
    @State private var noteColumn = -1
    @State private var kind = "expense"
    @State private var from = ""
    @State private var to = ""
    @State private var preview: [String: ConnorJSONValue] = [:]
    @State private var selected: [String: ConnorJSONValue]?
    @State private var raw: [String: ConnorJSONValue]?
    private let originReviewID: String?
    @State private var decisions: [Int: [String: ConnorJSONValue]] = [:]
    @State private var decisionNote = ""
    @State private var targetID = ""
    @State private var target: [String: ConnorJSONValue]?
    @State private var savingReview = false
    @State private var requestID = UUID().uuidString
    @State private var requestSignature: Data?
    @State private var busy = false
    @State private var generation = 0
    @State private var failure: String?
    init(model: AccountLedgerFeatureModel, draft: [String: ConnorJSONValue], initial: [String: ConnorJSONValue]? = nil, originReviewID: String? = nil, onBack: @escaping () -> Void) {
        self.model = model; self.draft = draft; self.onBack = onBack; self.originReviewID = originReviewID; owner = model.runtime.contextStamp; bookID = model.selectedBookID ?? ""
        if let initial, case let .object(m)? = initial["mapping"], case let .object(p)? = initial["preview"] {
            _dateColumn = State(initialValue: AccountLedgerImportDraft.integer(m,"dateColumn") ?? -1); _amountColumn = State(initialValue: AccountLedgerImportDraft.integer(m,"amountColumn") ?? -1); _noteColumn = State(initialValue: AccountLedgerImportDraft.integer(m,"noteColumn") ?? -1)
            _kind = State(initialValue: AccountLedgerContract.text(m,"kind")); _from = State(initialValue: AccountLedgerContract.text(m,"fromAccountId")); _to = State(initialValue: AccountLedgerContract.text(m,"toAccountId")); _preview = State(initialValue: p)
            if case let .array(values)? = initial["decisions"] { var items: [Int: [String: ConnorJSONValue]] = [:]; for value in values { if case let .object(d) = value, let i = AccountLedgerImportDraft.integer(d,"rowIndex") { items[i] = d } }; _decisions = State(initialValue: items) }
        }
    }
    #if os(macOS)
    private let height: CGFloat = 40
    #else
    private let height: CGFloat = 48
    #endif
    private func text(_ v: [String: ConnorJSONValue], _ key: String) -> String { AccountLedgerContract.text(v,key) }
    private func integer(_ v: [String: ConnorJSONValue], _ key: String) -> Int { AccountLedgerImportDraft.integer(v,key) ?? 0 }
    private func rows(_ v: [String: ConnorJSONValue], _ key: String = "rows") -> [[String: ConnorJSONValue]] { guard case let .array(a)? = v[key] else { return [] }; return a.compactMap { if case let .object(o) = $0 { return o }; return nil } }
    private var id: String { text(draft,"id") }
    private var current: Bool { model.runtime.contextStamp == owner && model.selectedBookID == bookID && (model.selectedDraftID == id || originReviewID != nil && model.selectedReviewID == originReviewID) && model.section == "导入草稿" && model.form.isEmpty && model.detailActive }
    private var accounts: [[String: ConnorJSONValue]] { model.accounts.filter { $0["archived"] != .bool(true) && text($0,"accountType") != "equity" } }
    private var inputKey: String { [String(dateColumn),String(amountColumn),String(noteColumn),kind,from,to].joined(separator: "|") }
    private var mapping: [String: ConnorJSONValue] { ["dateColumn": .number(Double(dateColumn)),"amountColumn": .number(Double(amountColumn)),"noteColumn": .number(Double(noteColumn)),"kind": .string(kind),"fromAccountId": .string(from),"toAccountId": .string(to)] }
    private func status(_ s: String) -> String { switch s { case "new": return "候选新增"; case "linked": return "关联"; case "skip": return "跳过"; case "error": return "错误"; default: return "待核对" } }
    private func reason(_ s: String) -> String { switch s { case "column_count": return "列数与表头不符"; case "date_format": return "日期须为有效的 yyyy-MM-dd"; case "amount_format": return "金额须为本币精度范围内的正十进制数"; case "before_account_opening": return "日期早于账户开通日"; case "source_missing": return "原始行尚未同步齐备"; case "source_pending": return "来源尚未齐备或有版本争议"; case "ledger_conflict": return "账本或所选账户版本待核对"; case "same_day_amount": return "同日同额可能重复，请逐项核对"; default: return s } }
    var body: some View {
        VStack(alignment: .leading,spacing: 12) {
            Button("← 返回") { back() }.frame(minHeight: height)
            if let raw { rawView(raw) }
            else if let selected { rowView(selected) }
            else if !preview.isEmpty { previewView }
            else { formView }
            if busy { Text("正在读取…") }
            if let failure { Text(failure).foregroundStyle(.red) }
        }.font(.system(size: 14)).onChange(of: inputKey) { _,_ in invalidate() }.onChange(of: model.dataRevision) { _,_ in if !savingReview { invalidate(); failure = "资料已更新，未保存的行决定已清空，请重新预览。" } }.onDisappear { generation &+= 1 }
    }
    private var formView: some View {
        Group {
            Text("字段与账户映射").font(.title2)
            Text("本次所有行统一使用所选类型和借贷账户。日期须为 yyyy-MM-dd，金额为正十进制数；混合类型或其他格式仍需另行核对。可保存逐行核对决定，不会记账。")
            columnPicker("日期列",selection: $dateColumn); columnPicker("金额列",selection: $amountColumn); columnPicker("备注列",selection: $noteColumn,optional: true)
            Picker("统一类型",selection: $kind) { Text("支出").tag("expense"); Text("收入").tag("income"); Text("转账").tag("transfer"); Text("还款").tag("repayment") }.frame(minHeight: height)
            accountPicker("资金来源 / 贷方",selection: $from); accountPicker("资金去向 / 借方",selection: $to)
            Button("预览逐行结果") { Task { await load(0) } }.frame(minHeight: height).disabled(busy)
        }
    }
    private func columnPicker(_ title: String, selection: Binding<Int>, optional: Bool = false) -> some View {
        let headers = (try? AccountLedgerImportDraft.strings(draft,"headers")) ?? []
        return Picker(title,selection: selection) { Text(optional ? "不映射备注" : "请选择").tag(-1); ForEach(headers.indices,id: \.self) { i in Text("第 " + String(i + 1) + " 列 · " + headers[i]).tag(i) } }.frame(minHeight: height)
    }
    private func accountPicker(_ title: String, selection: Binding<String>) -> some View {
        Picker(title,selection: selection) { Text("请选择").tag(""); ForEach(accounts.indices,id: \.self) { i in Text(text(accounts[i],"name")).tag(text(accounts[i],"id")) } }.frame(minHeight: height)
    }
    private var previewView: some View {
        let values = rows(preview)
        return Group {
            Text("导入映射预览").font(.title2); Text("本页为映射预览，正式结果以入账批次为准。同日同额只列待核对，不自动跳过或合并。")
            if case let .object(counts)? = preview["counts"] { Text(["new","linked","skip","review","error"].map { status($0) + " " + String(integer(counts,$0)) }.joined(separator: " · ") + " · 总行数 " + String(integer(preview,"totalRowCount"))) }
            Text("统一类型：" + kind + " · 贷方：" + from + " · 借方：" + to)
            ForEach(values.indices,id: \.self) { index in let row = values[index]; Button { choose(row) } label: { Text("第 " + String(integer(row,"rowIndex")) + " 条 · " + status(text(row,"status")) + " · " + reason(text(row,"reason")) + choiceLabel(row)).frame(maxWidth: .infinity,minHeight: height,alignment: .leading) } }
            if integer(preview,"offset") > 0 { Button("上一页") { Task { await load(max(0,integer(preview,"offset") - 100)) } }.frame(minHeight: height).disabled(busy) }
            if preview["hasMore"] == .bool(true) { Button("下一页") { Task { await load(integer(preview,"offset") + 100) } }.frame(minHeight: height).disabled(busy) }
            Text("本次已暂存 " + String(decisions.count) + " 条决定；其余候选新增默认保留，待核对和错误行保持待处理。")
            Button("保存核对快照（不入账）") { Task { await saveReview() } }.frame(minHeight: height).disabled(busy || preview["readyForReview"] != .bool(true))
            Text("预览依据：" + text(preview,"basis")).textSelection(.enabled)
        }
    }
    @ViewBuilder private func rowView(_ row: [String: ConnorJSONValue]) -> some View {
        Text("第 " + String(integer(row,"rowIndex")) + " 条 · " + status(text(row,"status"))).font(.title2); Text(reason(text(row,"reason")))
        if case let .object(p)? = row["proposal"] { Text("日期：" + text(p,"businessDate") + " · " + model.currency + " " + ledgerMoney(text(p,"amountMinor"),model.currency)); Text(text(p,"note")).textSelection(.enabled) }
        if case let .array(ids)? = row["candidateTransactionIds"], !ids.isEmpty { Text("可能重复流水（最多20条）："); ForEach(ids.indices,id: \.self) { index in if case let .string(id) = ids[index] { Text(id).textSelection(.enabled) } } }
        if case let .array(indices)? = row["candidateRowIndices"], !indices.isEmpty { Text("同文件可能重复行（最多20条）："); ForEach(indices.indices,id: \.self) { index in if case let .number(n) = indices[index] { Text(String(Int(n))) } } }
        decisionView(row)
        Text("来源记录：" + text(row,"sourceId")).textSelection(.enabled); Button("查看原始单元格") { Task { await openRaw(row) } }.frame(minHeight: height).disabled(busy)
    }
    @ViewBuilder private func rawView(_ value: [String: ConnorJSONValue]) -> some View {
        Text("原始第 " + String(integer(value,"startLine")) + " 行").font(.title2)
        if let cells = try? AccountLedgerImportDraft.strings(value,"cells") { ForEach(cells.indices,id: \.self) { i in Text("第 " + String(i + 1) + " 列"); Text(cells[i]).textSelection(.enabled) } }
        Text("来源记录：" + text(value,"id")).textSelection(.enabled)
    }
    private func invalidate() { generation &+= 1; busy = false; preview = [:]; selected = nil; raw = nil; decisions = [:]; target = nil; decisionNote = ""; targetID = "" }
    private func back() { generation &+= 1; busy = false; failure = nil; if raw != nil { raw = nil } else if selected != nil { selected = nil } else if !preview.isEmpty { preview = [:] } else { onBack() } }
    private func load(_ offset: Int) async {
        guard current, !busy else { return }; generation &+= 1; let expected = generation; busy = true
        defer { if generation == expected { busy = false } }
        let service = model.runtime.service; let owner = owner; let bookID = bookID; let id = id; let mapping = mapping
        do { let value = try await Task.detached { try service.store.inContext(expected: owner) { try service.previewCSVMapping(bookID: bookID,id: id,mapping: mapping,offset: offset,limit: 100) } }.value
            guard !Task.isCancelled, generation == expected, current else { return }; if !preview.isEmpty && text(preview,"basis") != text(value,"basis") { decisions = [:]; failure = "预览依据已变化，旧决定已清空。" }; preview = value; selected = nil; raw = nil
        } catch { if generation == expected, current { failure = error.localizedDescription } }
    }
    private func openRaw(_ row: [String: ConnorJSONValue]) async {
        guard current, !busy else { return }; generation &+= 1; let expected = generation; busy = true
        defer { if generation == expected { busy = false } }
        let service = model.runtime.service; let owner = owner; let id = text(row,"sourceId"); let revision = text(row,"sourceRevisionId")
        do { let value = try await Task.detached { try service.store.inContext(expected: owner) { guard let value = try service.store.get(collection: "finance_sources",id: id), AccountLedgerContract.text(value,"revisionId") == revision else { throw AccountLedgerError.invalid("原始行未到达或来源已变化，请重新预览。") }; return value } }.value
            guard !Task.isCancelled, generation == expected, current else { return }; raw = value; failure = nil
        } catch { if generation == expected, current { failure = error.localizedDescription } }
    }
    private func choiceLabel(_ row: [String: ConnorJSONValue]) -> String { guard let d = decisions[integer(row,"rowIndex")] else { return "" }; return " · 暂存：" + AccountLedgerReviewUI.action(text(d,"action")) }
    private func choose(_ row: [String: ConnorJSONValue]) { selected = row; let d = decisions[integer(row,"rowIndex")] ?? [:]; decisionNote = text(d,"note"); targetID = text(d,"transactionId"); target = nil; failure = nil }
    @ViewBuilder private func decisionView(_ row: [String: ConnorJSONValue]) -> some View {
        Text(choiceLabel(row).isEmpty ? "尚无手动决定" : choiceLabel(row))
        TextField("核对说明（跳过、关联或保留同日同额行须填写）",text: $decisionNote,axis: .vertical).frame(minHeight: height)
        if text(row,"status") == "new" || text(row,"status") == "review" && text(row,"reason") == "same_day_amount" { Button("暂存：保留为新增") { queue(row,"include") }.frame(minHeight: height).disabled(busy) }
        Button("暂存：跳过此行") { queue(row,"skip") }.frame(minHeight: height).disabled(busy)
        TextField("关联已有流水 ID",text: $targetID).frame(minHeight: height).onChange(of: targetID) { _,_ in target = nil }
        Button("读取并核对目标流水") { Task { await readTarget() } }.frame(minHeight: height).disabled(busy || targetID.isEmpty)
        if let target {
            Text(AccountLedgerReviewUI.transaction(target,currency: model.currency)).textSelection(.enabled)
            Text("目标版本：" + text(target,"revisionId")).textSelection(.enabled)
            Button("暂存：关联上述版本") { queue(row,"link") }.frame(minHeight: height).disabled(busy || !(text(row,"status") == "new" || text(row,"status") == "review" && text(row,"reason") == "same_day_amount"))
        }
        Button("清除本行手动决定") { decisions.removeValue(forKey: integer(row,"rowIndex")); decisionNote = ""; target = nil; targetID = "" }.frame(minHeight: height).disabled(busy)
        Text("暂存只保留在此页面；保存核对快照后才持久保存。关联操作保存时会再次校验金额、日期、类型与版本。")
    }
    private func queue(_ row: [String: ConnorJSONValue], _ action: String) {
        guard current, !busy else { return }
        guard !decisionNote.contains("\0"), decisionNote.utf8.count <= 4096 else { failure = "说明须不含空字符且不超过 4096 UTF-8 字节。"; return }
        let weak = text(row,"status") == "review" && text(row,"reason") == "same_day_amount"
        guard action == "include" && !weak || !decisionNote.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { failure = "请填写核对说明。"; return }
        let index = integer(row,"rowIndex"); var d: [String: ConnorJSONValue] = ["rowIndex": .number(Double(index)),"action": .string(action),"note": .string(decisionNote)]
        if action == "link" { guard let target else { failure = "请先读取目标版本。"; return }; d["transactionId"] = target["id"]; d["expectedRevisionId"] = target["revisionId"] }
        decisions[index] = d; failure = nil
    }
    private func readTarget() async {
        guard current, !busy else { return }; generation &+= 1; let expected = generation; busy = true; target = nil
        defer { if generation == expected { busy = false } }
        let service = model.runtime.service; let owner = owner; let bookID = bookID; let targetID = targetID
        do { let value = try await Task.detached { try service.store.inContext(expected: owner) { guard let v = try service.store.get(collection: "finance_transactions",id: targetID), AccountLedgerContract.text(v,"bookId") == bookID, v["voided"] != .bool(true) else { throw AccountLedgerError.invalid("当前账本未找到此流水。") }; return v } }.value
            guard !Task.isCancelled, current, generation == expected else { return }; target = value; failure = nil
        } catch { if current, generation == expected { failure = error.localizedDescription } }
    }
    private func saveReview() async {
        guard current, !busy else { return }; generation &+= 1; let expected = generation; busy = true; savingReview = true
        defer { savingReview = false; if generation == expected { busy = false } }
        let mapping = mapping; let basis = text(preview,"basis"); let choices = decisions.keys.sorted().compactMap { decisions[$0].map(ConnorJSONValue.object) }
        let signatureValue: [String: ConnorJSONValue] = ["mapping": .object(mapping),"basis": .string(basis),"decisions": .array(choices)]
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        do {
            let signature = try encoder.encode(signatureValue); if requestSignature != signature { requestSignature = signature; requestID = UUID().uuidString }
            let service = model.runtime.service; let owner = owner; let bookID = bookID; let id = id; let request = requestID
            let value = try await Task.detached { try service.store.inContext(expected: owner) { try service.saveCSVReview(bookID: bookID,draftID: id,mapping: mapping,expectedBasis: basis,decisions: choices,requestID: request) } }.value
            guard !Task.isCancelled, current, generation == expected else { return }; model.showReview(text(value,"id"))
        } catch { if current, generation == expected { failure = error.localizedDescription } }
    }

}
