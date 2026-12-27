import SwiftUI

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
    @State private var busy = false
    @State private var generation = 0
    @State private var failure: String?
    init(model: AccountLedgerFeatureModel, draft: [String: ConnorJSONValue], onBack: @escaping () -> Void) { self.model = model; self.draft = draft; self.onBack = onBack; owner = model.runtime.contextStamp; bookID = model.selectedBookID ?? "" }
    #if os(macOS)
    private let height: CGFloat = 40
    #else
    private let height: CGFloat = 48
    #endif
    private func text(_ v: [String: ConnorJSONValue], _ key: String) -> String { AccountLedgerContract.text(v,key) }
    private func integer(_ v: [String: ConnorJSONValue], _ key: String) -> Int { AccountLedgerImportDraft.integer(v,key) ?? 0 }
    private func rows(_ v: [String: ConnorJSONValue], _ key: String = "rows") -> [[String: ConnorJSONValue]] { guard case let .array(a)? = v[key] else { return [] }; return a.compactMap { if case let .object(o) = $0 { return o }; return nil } }
    private var id: String { text(draft,"id") }
    private var current: Bool { model.runtime.contextStamp == owner && model.selectedBookID == bookID && model.selectedDraftID == id && model.section == "导入草稿" && model.form.isEmpty && model.detailActive }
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
        }.font(.system(size: 14)).onChange(of: inputKey) { _,_ in invalidate() }.onChange(of: model.dataRevision) { _,_ in invalidate() }.onDisappear { generation &+= 1 }
    }
    private var formView: some View {
        Group {
            Text("字段与账户映射").font(.title2)
            Text("本次所有行统一使用所选类型和借贷账户。日期须为 yyyy-MM-dd，金额为正十进制数；混合类型或其他格式仍需另行核对。这里只预览，不会记账。")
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
            Text("导入映射预览").font(.title2); Text("尚未入账。同日同额只列待核对，不自动跳过或合并。")
            if case let .object(counts)? = preview["counts"] { Text(["new","linked","skip","review","error"].map { status($0) + " " + String(integer(counts,$0)) }.joined(separator: " · ") + " · 总行数 " + String(integer(preview,"totalRowCount"))) }
            Text("统一类型：" + kind + " · 贷方：" + from + " · 借方：" + to)
            ForEach(values.indices,id: \.self) { index in let row = values[index]; Button { selected = row } label: { Text("第 " + String(integer(row,"rowIndex")) + " 条 · " + status(text(row,"status")) + " · " + reason(text(row,"reason"))).frame(maxWidth: .infinity,minHeight: height,alignment: .leading) } }
            if integer(preview,"offset") > 0 { Button("上一页") { Task { await load(max(0,integer(preview,"offset") - 100)) } }.frame(minHeight: height).disabled(busy) }
            if preview["hasMore"] == .bool(true) { Button("下一页") { Task { await load(integer(preview,"offset") + 100) } }.frame(minHeight: height).disabled(busy) }
            Text("预览依据：" + text(preview,"basis")).textSelection(.enabled)
        }
    }
    @ViewBuilder private func rowView(_ row: [String: ConnorJSONValue]) -> some View {
        Text("第 " + String(integer(row,"rowIndex")) + " 条 · " + status(text(row,"status"))).font(.title2); Text(reason(text(row,"reason")))
        if case let .object(p)? = row["proposal"] { Text("日期：" + text(p,"businessDate") + " · 金额最小单位：" + text(p,"amountMinor")); Text(text(p,"note")).textSelection(.enabled) }
        if case let .array(ids)? = row["candidateTransactionIds"], !ids.isEmpty { Text("可能重复流水（最多20条）："); ForEach(ids.indices,id: \.self) { index in if case let .string(id) = ids[index] { Text(id).textSelection(.enabled) } } }
        if case let .array(indices)? = row["candidateRowIndices"], !indices.isEmpty { Text("同文件可能重复行（最多20条）："); ForEach(indices.indices,id: \.self) { index in if case let .number(n) = indices[index] { Text(String(Int(n))) } } }
        Text("来源记录：" + text(row,"sourceId")).textSelection(.enabled); Button("查看原始单元格") { Task { await openRaw(row) } }.frame(minHeight: height).disabled(busy)
    }
    @ViewBuilder private func rawView(_ value: [String: ConnorJSONValue]) -> some View {
        Text("原始第 " + String(integer(value,"startLine")) + " 行").font(.title2)
        if let cells = try? AccountLedgerImportDraft.strings(value,"cells") { ForEach(cells.indices,id: \.self) { i in Text("第 " + String(i + 1) + " 列"); Text(cells[i]).textSelection(.enabled) } }
        Text("来源记录：" + text(value,"id")).textSelection(.enabled)
    }
    private func invalidate() { generation &+= 1; busy = false; preview = [:]; selected = nil; raw = nil }
    private func back() { generation &+= 1; busy = false; failure = nil; if raw != nil { raw = nil } else if selected != nil { selected = nil } else if !preview.isEmpty { preview = [:] } else { onBack() } }
    private func load(_ offset: Int) async {
        guard current, !busy else { return }; generation &+= 1; let expected = generation; busy = true
        defer { if generation == expected { busy = false } }
        let service = model.runtime.service; let owner = owner; let bookID = bookID; let id = id; let mapping = mapping
        do { let value = try await Task.detached { try service.store.inContext(expected: owner) { try service.previewCSVMapping(bookID: bookID,id: id,mapping: mapping,offset: offset,limit: 100) } }.value
            guard !Task.isCancelled, generation == expected, current else { return }; preview = value; selected = nil; raw = nil; failure = nil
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
}
