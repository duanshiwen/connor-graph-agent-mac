import Foundation
import SwiftUI

enum CarryUI { static func reason(_ code: String) -> String { switch code {case "source_budget_missing": return "来源预算资料缺失"; case "target_budget_missing": return "目标预算资料缺失"; case "source_period_not_closed": return "来源期间尚未结束"; case "periods_not_adjacent": return "预算期间不相邻"; case "budget_scope_mismatch": return "预算范围不一致"; case "currency_mismatch": return "币种不一致"; case "source_competing_carries": return "来源同时被其他结转占用"; case "source_revision_changed": return "来源预算版本已变化"; case "target_revision_changed": return "目标预算版本已变化"; case "source_amounts_incomplete": return "来源流水仍待核对"; case "target_amounts_incomplete": return "本期流水仍待核对"; case "source_carry_unavailable": return "上期结转依据不齐备"; case "carry_conflict": return "结转关系有版本争议"; case "budget_conflict": return "预算有版本争议"; case "book_conflict": return "账本有版本争议"; case "carry_reference_changed": return "原结转引用已变化"; case "carry_identity_previously_existed": return "关系曾存在，请先核对历史"; case "target_budget_archived": return "目标预算已归档"; case "carry_missing": return "原结转关系缺失"; case "carry_calculation_unavailable": return "结转暂不可计算"; case "carry_cycle": return "结转关系形成循环"; case "target_competing_carries": return "本期存在多项结转来源"; case "category_conflict": return "支出分类有版本争议"; case "category_unavailable": return "原支出分类资料暂不可用"; case "source_budget_conflict": return "来源预算有版本争议"; case "source_currency_mismatch": return "来源币种不一致"; case "carry_budget_revision_changed": return "结转所引用的预算版本已变化"; case "carry_missing_reference": return "结转引用资料缺失"; case "carry_book_or_currency_mismatch": return "结转的账本或币种不一致"; default: return "结转资料不齐备，请核对预算与来源" } } }

@MainActor @Observable final class AccountLedgerCarryDraft {
    var source = ""
    var action = "set"
    var reason = ""
    var preview: [String: ConnorJSONValue]?
    var requests: [String: String] = [:]
    func changed() { preview = nil }
}

@MainActor struct AccountLedgerCarryListView: View {
    @Bindable var model: AccountLedgerFeatureModel
    private let owner: String, book: String
    @State private var page: BudgetUI.Record = [:]
    @State private var offset = 0
    @State private var generation = 0
    @State private var failure: String?
    init(model: AccountLedgerFeatureModel) { self.model = model; owner = model.runtime.contextStamp; book = model.selectedBookID ?? "" }
    private var current: Bool { model.runtime.contextStamp == owner && model.selectedBookID == book && model.listSection == "预算" }
    var body: some View {
        VStack(alignment: .leading,spacing: 12) {
            Text("结转关系 · 共 \(BudgetUI.integer(page,"totalCount")) 项（包括停用）").font(.headline)
            Text("原预算资料缺失时，仍可从这里核对历史并停用关系。")
            ForEach(Array(BudgetUI.rows(page).enumerated()),id: \.offset) { _,row in
                let status = row["enabled"] == .bool(true) ? "启用" : "停用"
                let source = BudgetUI.text(row,"sourceBudgetId")
                let target = BudgetUI.text(row,"targetBudgetId")
                Button {
                    model.selectedBudgetID = target
                    model.form = "budget-carry-list"
                    model.detailActive = true
                } label: { Text(verbatim: "\(status) · \(source) → \(target)").frame(maxWidth: .infinity,minHeight: BudgetUI.height,alignment: .leading) }
            }
            if offset > 0 { Button { offset = max(0,offset - 20) } label: { Text("上一页结转关系").frame(minHeight: BudgetUI.height) } }
            if page["hasMore"] == .bool(true) { Button { offset += 20 } label: { Text("下一页结转关系").frame(minHeight: BudgetUI.height) } }
            if let failure { Text(failure).foregroundStyle(.red) }
        }.task(id: "\(model.dataRevision)|\(offset)") { await load() }.onDisappear { generation &+= 1 }
    }
    private func load() async {
        generation &+= 1; let g = generation, offset = offset; let service = model.runtime.service, owner = owner, book = book
        do { let result = try await Task.detached { try service.store.inContext(expected: owner) { try service.budgetCarryRelations(bookID: book,includeDisabled: true,offset: offset,limit: 20) } }.value; guard !Task.isCancelled,current,g == generation else { return }; page = result; failure = nil } catch { if current,g == generation { failure = error.localizedDescription } }
    }
}

@MainActor struct AccountLedgerCarryView: View {
    @Bindable var model: AccountLedgerFeatureModel
    let id: String
    private let owner: String, book: String, form: String
    @State private var data: BudgetUI.Record = [:]
    @State private var draft: AccountLedgerCarryDraft?
    @State private var generation = 0
    @State private var historyOffset = 0
    @State private var busy = false
    @State private var confirmation = false
    @State private var failure: String?
    init(model: AccountLedgerFeatureModel,id: String) { self.model = model; self.id = id; owner = model.runtime.contextStamp; book = model.selectedBookID ?? ""; form = model.form }
    private var current: Bool { model.runtime.contextStamp == owner && model.selectedBookID == book && model.selectedBudgetID == id && model.section == "预算" && model.detailActive && model.form == form }
    private var key: String { owner + "|" + book + "|" + id }
    private var view: BudgetUI.Record { BudgetUI.object(data,"view") ?? [:] }
    private var root: BudgetUI.Record? { BudgetUI.object(view,"budget") }
    private var relation: BudgetUI.Record? { BudgetUI.object(view,"relationship") }
    private var currency: String { BudgetUI.text(view,"currency") }
    private var choices: [BudgetUI.Record] { BudgetUI.rows(data,"budgets").filter { row in BudgetUI.text(row,"id") != id && (root == nil || BudgetUI.text(row,"currency") == currency && BudgetUI.text(row,"toExclusive") == BudgetUI.text(root,"fromDate") && BudgetUI.text(row,"scope") == BudgetUI.text(root,"scope") && BudgetUI.text(row,"categoryId") == BudgetUI.text(root,"categoryId")) } }
    var body: some View {
        VStack(alignment: .leading,spacing: 12) {
            Button { back() } label: { Text("← 返回预算（保留草稿）").frame(minHeight: BudgetUI.height) }.disabled(busy)
            Text("预算结转").font(.title2)
            Text("只将已结束相邻期间的正剩余额度带入本期，不创造资产。总预算和分类预算分别核对。")
            if let draft {
                Text(root == nil ? "原目标预算资料缺失 · " + id : BudgetUI.text(root,"name")).font(.headline)
                Text("基础额度：" + BudgetUI.amount(view,"baseLimitMinor",currency)); Text("结转额度：" + BudgetUI.amount(view,"carryInMinor",currency)); Text("有效额度：" + BudgetUI.amount(view,"effectiveLimitMinor",currency)); Text("已知实际净费用：" + BudgetUI.amount(view,"recordedUsedMinor",currency))
                reasons(view)
                Picker("结转动作",selection: Binding(get: { draft.action },set: { draft.action = $0; draft.changed() })) { Text("设置或调整结转").tag("set"); Text("停用原关系").tag("disable") }.frame(minHeight: BudgetUI.height)
                if draft.action == "set" {
                    Picker("相邻来源预算",selection: Binding(get: { draft.source },set: { draft.source = $0; draft.changed() })) { Text("请选择").tag(""); ForEach(Array(choices.enumerated()),id: \.offset) { _,row in
                let part0 = BudgetUI.text(row,"name")
                let part1 = " · "
                let part2 = BudgetUI.text(row,"fromDate")
                let part3 = " 至 "
                let part4 = BudgetUI.text(row,"toExclusive")
                Text(verbatim: [part0, part1, part2, part3, part4].joined()).tag(BudgetUI.text(row,"id")) } }.frame(minHeight: BudgetUI.height)
                } else { Text("保留原引用：" + BudgetUI.text(relation,"sourceBudgetId") + " → " + id + "；缺失预算时仍可明确停用。") }
                TextField("说明（停用必填）",text: Binding(get: { draft.reason },set: { draft.reason = $0; draft.changed() })).textFieldStyle(.roundedBorder).frame(minHeight: BudgetUI.height)
                Button { Task { await inspect(draft,offset: 0) } } label: { Text("预览本期和后继影响").frame(minHeight: BudgetUI.height) }
                if let preview = draft.preview { previewContent(preview,draft: draft) }
                Button { model.carryDrafts.removeValue(forKey: key); self.draft = nil; Task { await load() } } label: { Text("放弃草稿并重新读取").frame(minHeight: BudgetUI.height) }
                historyContent
            } else { Text("正在读取结转资料…") }
            if let failure { Text(failure).foregroundStyle(.red) }
        }.font(.system(size: 14)).disabled(busy).task(id: "\(model.dataRevision)|\(historyOffset)") { await load() }.onDisappear { generation &+= 1 }
        .confirmationDialog("保存这次结转预览？",isPresented: $confirmation) { Button("确认保存") { if let draft,let preview = draft.preview { Task { await commit(preview,draft: draft) } } }; Button("返回核对",role: .cancel) {} } message: { Text("已展示本期和后继预算影响。只改变计划额度，不转账、不付款。") }
    }
    @ViewBuilder private func reasons(_ row: BudgetUI.Record) -> some View {
        if case let .array(values)? = row["blockingReasons"] { ForEach(values.indices,id: \.self) { i in if case let .string(code) = values[i] { Text(CarryUI.reason(code)) } } }
    }
    @ViewBuilder private func previewContent(_ p: BudgetUI.Record,draft: AccountLedgerCarryDraft) -> some View {
        let source = BudgetUI.object(p,"source") ?? [:], before = BudgetUI.object(p,"before") ?? [:], after = BudgetUI.object(p,"after") ?? [:]
        Text("来源有效额度：" + BudgetUI.amount(source,"effectiveLimitMinor",currency) + "；已知费用：" + BudgetUI.amount(source,"recordedUsedMinor",currency))
        Text(verbatim: ["预览后本期基础额度：", BudgetUI.amount(after,"baseLimitMinor",currency), "；结转额度：", BudgetUI.amount(after,"carryInMinor",currency), "；有效额度：", BudgetUI.amount(after,"effectiveLimitMinor",currency)].joined())
        Text("目标有效额度：" + BudgetUI.amount(before,"effectiveLimitMinor",currency) + " → " + BudgetUI.amount(after,"effectiveLimitMinor",currency)).font(.headline)
        Text("影响共 \(BudgetUI.integer(p,"totalImpactCount")) 项；另有 \(BudgetUI.integer(p,"unavailableTargetCount")) 项目标资料不可用。")
        ForEach(Array(BudgetUI.rows(p).enumerated()),id: \.offset) { _,row in
                let part0 = BudgetUI.text(row,"name")
                let part1 = " · "
                let part2 = BudgetUI.amount(BudgetUI.object(row,"before") ?? [:],"effectiveLimitMinor",currency)
                let part3 = " → "
                let part4 = BudgetUI.amount(BudgetUI.object(row,"after") ?? [:],"effectiveLimitMinor",currency)
                Text(verbatim: [part0, part1, part2, part3, part4].joined()) }
        let offset = BudgetUI.integer(p,"offset")
        if offset > 0 { Button { Task { await inspect(draft,offset: max(0,offset - 20)) } } label: { Text("上一页影响").frame(minHeight: BudgetUI.height) } }
        if p["hasMore"] == .bool(true) { Button { Task { await inspect(draft,offset: offset + 20) } } label: { Text("下一页影响").frame(minHeight: BudgetUI.height) } }
        reasons(p)
        Button { confirmation = true } label: { Text("确认这次预览…").frame(minHeight: BudgetUI.height) }.disabled(p["canSubmit"] != .bool(true))
    }
    @ViewBuilder private var historyContent: some View {
        let h = BudgetUI.object(data,"history") ?? [:]
        Text("结转修订历史 · 共 \(BudgetUI.integer(h,"totalCount")) 条").font(.headline)
        ForEach(Array(BudgetUI.rows(h).enumerated()),id: \.offset) { _,row in
                let part0 = (row["enabled"] == .bool(true) ? "启用" : "停用")
                let part1 = " · "
                let part2 = BudgetUI.text(row,"recordedAt")
                let part3 = "\n"
                let part4 = BudgetUI.text(row,"sourceBudgetId")
                let part5 = " → "
                let part6 = id
                let part7 = "\n"
                let part8 = BudgetUI.text(row,"reason")
                let part9 = "\n版本："
                let part10 = BudgetUI.text(row,"revisionId")
                Text(verbatim: [part0, part1, part2, part3, part4, part5, part6, part7, part8, part9, part10].joined()) }
        if historyOffset > 0 { Button { historyOffset = max(0,historyOffset - 20) } label: { Text("较新修订").frame(minHeight: BudgetUI.height) } }
        if h["hasMore"] == .bool(true) { Button { historyOffset += 20 } label: { Text("较早修订").frame(minHeight: BudgetUI.height) } }
    }
    private func back() { guard !busy else { return }; generation &+= 1; if form == "budget-carry-list" { model.form = ""; model.selectedBudgetID = nil; model.detailActive = false } else { model.form = ""; model.detailActive = true } }
    private func load() async {
        guard !busy else { return }; generation &+= 1; let g = generation; let service = model.runtime.service, owner = owner, book = book, id = id; let offset = historyOffset
        do { let result: BudgetUI.Record = try await Task.detached { try service.store.inContext(expected: owner) { try service.store.transaction { () throws -> BudgetUI.Record in let view = try service.budgetCarry(bookID: book,targetBudgetID: id,offset: 0,limit: 1); let plans = try service.store.list(collection: "finance_plans",bookID: book).filter { BudgetUI.text($0,"kind") == "budget" }; let history = try service.budgetCarryHistory(bookID: book,targetBudgetID: id,offset: offset,limit: 20); return ["view": .object(view),"budgets": .array(plans.map(ConnorJSONValue.object)),"history": .object(history)] } } }.value; guard !Task.isCancelled,current,generation == g else { return }; data = result; let value = BudgetUI.object(result,"view") ?? [:]; let d = model.carryDrafts[key] ?? AccountLedgerCarryDraft(); if d.source.isEmpty { d.source = BudgetUI.text(BudgetUI.object(value,"relationship"),"sourceBudgetId") }; model.carryDrafts[key] = d; draft = d; failure = nil } catch { if current,generation == g { failure = error.localizedDescription } }
    }
    private func inspect(_ draft: AccountLedgerCarryDraft,offset: Int) async {
        guard !busy,current else { return }; generation &+= 1; let g = generation; busy = true; defer { busy = false }; let action = draft.action, reason = draft.reason, prior = draft.preview; let source = action == "disable" ? BudgetUI.text(relation,"sourceBudgetId") : draft.source; let sr = action == "disable" ? BudgetUI.text(relation,"sourceBudgetRevisionId") : BudgetUI.text(choices.first { BudgetUI.text($0,"id") == source },"revisionId"); let tr = action == "disable" ? BudgetUI.text(relation,"targetBudgetRevisionId") : BudgetUI.text(root,"revisionId"); let service = model.runtime.service, owner = owner, book = book, id = id
        do { let p = try await Task.detached { try service.store.inContext(expected: owner) { try service.previewBudgetCarry(bookID: book,targetBudgetID: id,action: action,sourceBudgetID: source,sourceBudgetRevisionID: sr,targetBudgetRevisionID: tr,reason: reason,offset: offset,limit: 20) } }.value; guard !Task.isCancelled,current,generation == g else { return }; if offset > 0,let prior,BudgetUI.text(prior,"basis") != BudgetUI.text(p,"basis") { draft.preview = nil; throw AccountLedgerError.invalid("预算或费用已变化，请从第一页重新预览。") }; draft.preview = p; failure = nil } catch { if current,generation == g { failure = error.localizedDescription } }
    }
    private func commit(_ p: BudgetUI.Record,draft: AccountLedgerCarryDraft) async {
        guard !busy,current,p["canSubmit"] == .bool(true) else { return }; generation &+= 1; let g = generation; busy = true; defer { busy = false }; let intent: String
        do { let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]; intent = String(decoding: try encoder.encode(p),as: UTF8.self) } catch { failure = error.localizedDescription; return }
        let request = draft.requests[intent] ?? UUID().uuidString; draft.requests[intent] = request; let service = model.runtime.service, owner = owner, book = book, id = id
        do { _ = try await Task.detached { try service.store.inContext(expected: owner) { try service.saveBudgetCarry(bookID: book,targetBudgetID: id,action: BudgetUI.text(p,"action"),sourceBudgetID: BudgetUI.text(p,"sourceBudgetId"),sourceBudgetRevisionID: BudgetUI.text(p,"sourceBudgetRevisionId"),targetBudgetRevisionID: BudgetUI.text(p,"targetBudgetRevisionId"),reason: BudgetUI.text(p,"reason"),expectedRevisionID: BudgetUI.text(p,"expectedRevisionId"),basis: BudgetUI.text(p,"basis"),requestID: request) } }.value; guard !Task.isCancelled,current,generation == g else { return }; model.carryDrafts.removeValue(forKey: key); self.draft = nil; historyOffset = 0; busy = false; await load() } catch { if current,generation == g { failure = error.localizedDescription } }
    }
}
