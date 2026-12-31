import Foundation
import SwiftUI

@MainActor @Observable final class AccountLedgerAlertDraft {
    var enabled: Bool
    var points: String
    let expected: String
    var requests: [String: String] = [:]
    init(config: [String: ConnorJSONValue]?) { enabled = config?["enabled"] == .bool(true); points = config.map { AlertUI.percentText($0["thresholdBasisPoints"]) } ?? "80,100"; expected = BudgetUI.text(config,"revisionId") }
}
private enum AlertUI {
    static func percentText(_ raw: ConnorJSONValue?) -> String { guard case let .array(points)? = raw else { return "" }; return points.compactMap { if case let .number(n) = $0,let value = Int(exactly: n) { return BudgetUI.money(String(value),"CNY") }; return nil }.joined(separator: ",") }
    static func observationText(_ v: BudgetUI.Record) -> String {
        func level(_ n: Int) -> String { n == 0 ? "零额度超额" : percentText(.array([.number(Double(n))])) + "%" }
        let labels: [String: String] = ["book_archived":"账本已归档","budget_missing":"原预算资料缺失","budget_archived":"预算已归档","outside_budget_period":"不在当前预算期间","alert_config_missing":"尚无当前阈值设置","alert_disabled":"提醒未启用","device_unavailable":"本机设备身份不可用","foreign_device":"由其他设备负责","alert_config_conflict":"阈值设置版本待核对","budget_actual_unavailable":"当前费用或有效额度不可用","budget_amounts_incomplete":"当前接收资料尚未核对齐备"]
        let reasons: [String] = { guard case let .array(xs)? = v["blockingReasons"] else { return [] }; return xs.compactMap { if case let .string(k) = $0 { return labels[k] ?? "预算、账户、来源或结转资料需核对" }; return nil } }()
        let reached: [String] = { guard case let .array(xs)? = v["reachedLevels"] else { return [] }; return xs.compactMap { if case let .number(n) = $0,let value = Int(exactly: n) { return level(value) }; return nil } }()
        let count: Int = { if case let .array(xs)? = v["consumedLevels"] { return xs.count }; return 0 }()
        let candidate: Int? = { if case let .number(n)? = v["candidateLevel"] { return Int(exactly: n) }; return nil }()
        let status = !reasons.isEmpty ? "暂缓提醒：" + Array(Set(reasons)).sorted().joined(separator: "；") : candidate.map { "本次新候选：" + level($0) + "。是否已通知以投递记录为准。" } ?? "当前没有新的提醒候选，不重复触发已记录档位。"
        return "本期观察（仅当前接收资料）\n当前达到：" + (reached.isEmpty ? "尚未达到已配置阈值" : reached.joined(separator: "、")) + "\n本周期已有记录：" + String(count) + "档。删除当前记录不会重置提醒。\n" + status
    }
    static func parse(_ text: String) throws -> [Int] { let parts = text.replacingOccurrences(of: "，",with: ",").components(separatedBy: ","); guard (1...12).contains(parts.count) else { throw AccountLedgerError.invalid("请提供1至12项递增百分比，用逗号分隔。") }; var result: [Int] = [],previous = 0; for raw in parts { var part = raw.trimmingCharacters(in: .whitespacesAndNewlines); if part.hasSuffix("%") { part.removeLast() }; let minor = try AccountLedgerContract.parseBalance(part,currency: "CNY"); guard let n = Int(minor), n > previous,n <= 100000 else { throw AccountLedgerError.invalid("百分比须严格递增、大于0且不超过1000%，最多两位小数。") }; previous = n; result.append(n) }; return result }
}
@MainActor struct AccountLedgerAlertListView: View {
    @Bindable var model: AccountLedgerFeatureModel
    private let owner: String,book: String
    @State private var page: BudgetUI.Record = [:]
    @State private var offset = 0
    @State private var generation = 0
    @State private var failure: String?
    init(model: AccountLedgerFeatureModel) { self.model = model; owner = model.runtime.contextStamp; book = model.selectedBookID ?? "" }
    private var current: Bool { model.runtime.contextStamp == owner && model.selectedBookID == book && model.listSection == "预算" }
    var body: some View {
        VStack(alignment: .leading,spacing: 12) {
            Text("阈值提醒设置 · 共 \(BudgetUI.integer(page,"totalCount")) 项（包括停用）").font(.headline)
            Text("原预算资料缺失时，仍可查看设置历史并停用。")
            ForEach(Array(BudgetUI.rows(page).enumerated()),id: \.offset) { _,row in Button { model.selectedBudgetID = BudgetUI.text(row,"budgetId"); model.form = "budget-alert-list"; model.detailActive = true } label: { Text((row["enabled"] == .bool(true) ? "启用" : "停用") + " · " + BudgetUI.text(row,"budgetId") + " · 阈值设置").frame(maxWidth: .infinity,minHeight: BudgetUI.height,alignment: .leading) } }
            if offset > 0 { Button { offset = max(0,offset - 20) } label: { Text("上一页阈值设置").frame(minHeight: BudgetUI.height) } }
            if page["hasMore"] == .bool(true) { Button { offset += 20 } label: { Text("下一页阈值设置").frame(minHeight: BudgetUI.height) } }
            if let failure { Text(failure).foregroundStyle(.red) }
        }.task(id: "\(model.dataRevision)|\(offset)") { await load() }.onDisappear { generation &+= 1 }
    }
    private func load() async { generation &+= 1; let g = generation,offset = offset; let owner = owner,book = book,service = model.runtime.service
        do { let value = try await Task.detached { try service.store.inContext(expected: owner) { try service.budgetAlertSettings(bookID: book,includeDisabled: true,offset: offset,limit: 20) } }.value; guard !Task.isCancelled,current,g == generation else { return }; page = value; failure = nil } catch { if current,g == generation { failure = error.localizedDescription } }
    }
}
@MainActor struct AccountLedgerAlertView: View {
    @Bindable var model: AccountLedgerFeatureModel
    let id: String
    private let owner: String,book: String,form: String
    @State private var data: BudgetUI.Record = [:]
    @State private var draft: AccountLedgerAlertDraft?
    @State private var generation = 0
    @State private var historyOffset = 0
    @State private var busy = false
    @State private var confirmation = false
    @State private var failure: String?
    init(model: AccountLedgerFeatureModel,id: String) { self.model = model; self.id = id; owner = model.runtime.contextStamp; book = model.selectedBookID ?? ""; form = model.form }
    private var current: Bool { model.runtime.contextStamp == owner && model.selectedBookID == book && model.selectedBudgetID == id && model.section == "预算" && model.detailActive && model.form == form }
    private var key: String { owner + "|" + book + "|" + id }
    private var view: BudgetUI.Record { BudgetUI.object(data,"view") ?? [:] }
    private var config: BudgetUI.Record? { BudgetUI.object(view,"config") }
    private var plan: BudgetUI.Record? { BudgetUI.object(view,"plan") }
    private var local: BudgetUI.Record { BudgetUI.object(view,"localDevice") ?? [:] }
    private var stale: Bool { draft?.expected != BudgetUI.text(config,"revisionId") }
    private var ready: Bool { guard let draft else { return false }; return !busy && !stale && !(config == nil && view["hasHistoricalSettings"] == .bool(true)) && view["hasVersionConflicts"] != .bool(true) && (!(draft.enabled || config == nil) || plan != nil && plan?["archived"] != .bool(true) && local["available"] == .bool(true)) }
    var body: some View {
        VStack(alignment: .leading,spacing: 12) {
            Button { model.back() } label: { Text("← 返回预算（保留草稿）").frame(minHeight: BudgetUI.height) }
            Text("预算阈值提醒").font(.title2)
            Text("按本期已核对净费用与有效额度核对阈值。保存设置不表示系统已显示通知，也不自动付款。")
            if let draft {
                Text(plan == nil ? "原预算资料缺失 · " + id : BudgetUI.text(plan,"name")).font(.headline)
                Text(config?["enabled"] == .bool(true) ? (BudgetUI.text(config,"deviceId") == BudgetUI.text(local,"deviceId") ? "当前由本机负责" : "当前由其他设备负责") : "当前未启用")
                if config == nil && view["hasHistoricalSettings"] == .bool(true) { Text("旧设置已删除或尚未完整到达，历史仍可查看；请先核对当前同步版本。") }
                if local["available"] != .bool(true) { Text("本机设备身份暂不可用；仍可停用已有设置。") }
                if stale { Text("当前设置已变化，草稿仍保留；请放弃草稿并重新读取后核对。") }
                if view["hasVersionConflicts"] == .bool(true) { Text("预算或阈值设置有版本争议，请先到待核对事项处理。") }
                if let observation = BudgetUI.object(data,"observation") { Text(AlertUI.observationText(observation)) }
                Toggle("启用提醒，保存后由本机负责",isOn: Binding(get: { draft.enabled },set: { draft.enabled = $0 })).frame(minHeight: BudgetUI.height)
                TextField("百分比，例如80,100",text: Binding(get: { draft.points },set: { draft.points = $0 })).textFieldStyle(.roundedBorder).frame(minHeight: BudgetUI.height)
                Text("用逗号分隔1至12项递增百分比，最多两位小数；80表示80%。停用保留原归属设备。")
                Button { do { _ = try AlertUI.parse(draft.points); confirmation = true } catch { failure = error.localizedDescription } } label: { Text(draft.enabled ? "确认启用本机或接管…" : "确认停用…").frame(minHeight: BudgetUI.height) }.disabled(!ready)
                Button { model.alertDrafts.removeValue(forKey: key); self.draft = nil; Task { await load() } } label: { Text("放弃草稿并重新读取").frame(minHeight: BudgetUI.height) }
                historyContent
            } else { Text("正在读取预算阈值设置…") }
            if let failure { Text(failure).foregroundStyle(.red) }
        }.font(.system(size: 14)).disabled(busy).task(id: "\(model.dataRevision)") { await load() }.onDisappear { generation &+= 1 }
        .confirmationDialog(draft?.enabled == true ? "由本机启用或接管阈值提醒？" : "停用预算阈值提醒？",isPresented: $confirmation) { Button("确认保存") { if let draft { Task { await save(draft) } } }; Button("返回核对",role: .cancel) {} } message: { Text("只保存计划设置，不转账、不付款。接管时原设备离线可能仍已显示提醒，请核对记录。") }
    }
    @ViewBuilder private var historyContent: some View {
        let rows = BudgetUI.rows(data,"history")
        Text("设置修订历史 · 共 \(rows.count) 条").font(.headline)
        ForEach(Array(rows.dropFirst(historyOffset).prefix(20).enumerated()),id: \.offset) { _, row in
            let status = row["enabled"] == .bool(true) ? "启用" : "停用"
            let points = AlertUI.percentText(row["thresholdBasisPoints"])
            let device = BudgetUI.text(row,"deviceId")
            let revision = BudgetUI.text(row,"revisionId")
            Text(verbatim: "\(status) · 阈值 \(points)%\n归属设备：\(device)\n版本：\(revision)")
        }
        if historyOffset > 0 { Button { historyOffset = max(0,historyOffset - 20) } label: { Text("较新修订").frame(minHeight: BudgetUI.height) } }
        if historyOffset + 20 < rows.count { Button { historyOffset += 20 } label: { Text("较早修订").frame(minHeight: BudgetUI.height) } }
    }
    private func load() async { guard !busy else { return }; generation &+= 1; let g = generation; let service = model.runtime.service,owner = owner,book = book,id = id
        do { let value: BudgetUI.Record = try await Task.detached { try service.store.inContext(expected: owner) { try service.store.transaction { () throws -> BudgetUI.Record in let view = try service.budgetAlertSetting(bookID: book,budgetID: id); let history = Array(try service.store.history(collection: "finance_plans",id: BudgetUI.text(view,"configId")).reversed()); return ["view": .object(view),"observation": .object(try service.budgetAlertObservation(bookID: book,budgetID: id)),"history": .array(history.map(ConnorJSONValue.object))] } } }.value; guard !Task.isCancelled,current,g == generation else { return }; data = value; let d = model.alertDrafts[key] ?? AccountLedgerAlertDraft(config: BudgetUI.object(BudgetUI.object(value,"view") ?? [:],"config")); model.alertDrafts[key] = d; draft = d; failure = nil } catch { if current,g == generation { failure = error.localizedDescription } }
    }
    private func save(_ draft: AccountLedgerAlertDraft) async { guard current,ready else { return }; generation &+= 1; let g = generation; busy = true; defer { busy = false }; let service = model.runtime.service,owner = owner,book = book,id = id; let enabled = draft.enabled,expected = draft.expected; let device = enabled || config == nil ? BudgetUI.text(local,"deviceId") : BudgetUI.text(config,"deviceId")
        do { let points = try AlertUI.parse(draft.points); let intent: BudgetUI.Record = ["bookId": .string(book),"budgetId": .string(id),"deviceId": .string(device),"enabled": .bool(enabled),"thresholdBasisPoints": .array(points.map { .number(Double($0)) }),"expectedRevisionId": .string(expected)]; let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]; let token = String(decoding: try encoder.encode(intent),as: UTF8.self); let request = draft.requests[token] ?? UUID().uuidString; draft.requests[token] = request; _ = try await Task.detached { try service.store.inContext(expected: owner) { try service.setBudgetAlert(bookID: book,budgetID: id,deviceID: device,enabled: enabled,thresholds: points,expectedRevisionID: expected,requestID: request) } }.value; guard !Task.isCancelled,current,g == generation else { return }; model.alertDrafts.removeValue(forKey: key); self.draft = nil; historyOffset = 0; busy = false; await load() } catch { if current,g == generation { failure = error.localizedDescription } }
    }
}
