import Foundation
import Observation
import SwiftUI
private enum AllocationUI {
    typealias Record = [String: ConnorJSONValue]
    #if os(macOS)
    static let height: CGFloat = 40
    #else
    static let height: CGFloat = 48
    #endif
    static func text(_ v: Record?,_ k: String) -> String { AccountLedgerContract.text(v ?? [:],k) }
    static func object(_ v: Record,_ k: String) -> Record? { if case let .object(row)? = v[k] { return row }; return nil }
    static func rows(_ v: Record,_ k: String) -> [Record] { guard case let .array(rows)? = v[k] else { return [] }; return rows.compactMap { if case let .object(row) = $0 { return row }; return nil } }
    static func money(_ value: String,_ currency: String) -> String { if currency == "JPY" { return value }; let padded = String(repeating: "0",count: max(0,3-value.utf8.count)) + value; return String(padded.dropLast(2)) + "." + String(padded.suffix(2)) }
    static func block(_ code: String) -> String { switch code { case "no_allocation": return "尚未设置分配"; case "allocation_deleted_or_missing": return "旧清单缺失或删除"; case "allocation_conflict": return "清单有版本争议"; case "book_conflict": return "账本有争议"; case "funding_account_unavailable": return "资金账户不可用或期初未知"; case "funding_account_conflict": return "资金账户有争议"; case "currency_mismatch": return "币种不符"; case "reconciliation_missing": return "对账观察缺失"; case "reconciliation_stale": return "对账依据已变化"; case "reconciliation_version_changed": return "对账版本已变化"; case "reconciliation_conflict": return "对账有争议"; case "future_reconciliation": return "对账日期晚于今天"; case "funding_activity_after_reconciliation": return "对账后有资金活动"; case "positive_matched_balance_required": return "需已匹配的正余额"; case "goal_missing": return "目标缺失"; case "goal_funding_mismatch": return "目标资金账户不符"; case "goal_version_changed": return "目标版本已变化"; case "goal_conflict": return "目标有争议"; case "goal_not_active": return "目标未处于进行中"; case "goal_target_exceeded": return "超过目标额度"; case "goal_reserved_elsewhere": return "其他清单仍有目标占用"; case "balance_exceeded": return "超过已核对余额"; default: return "依据需重新核对" } }
    static func reasons(_ v: Record) -> String { guard case let .array(rows)? = v["blockingReasons"] else { return "" }; return rows.compactMap { if case let .string(code) = $0 { return block(code) }; return nil }.joined(separator: "、") }
}
@MainActor @Observable final class AccountLedgerAllocationDraft {
    let original: [String: ConnorJSONValue]?
    let currency: String
    let expected: String
    let goals: [[String: ConnorJSONValue]]
    let reports: [[String: ConnorJSONValue]]
    var action = "set"
    var report: String
    var reason = ""
    var amounts: [String: String] = [:]
    var preview: [String: ConnorJSONValue]?
    var previewIntent = Data()
    @ObservationIgnored var requests: [Data: String] = [:]
    init(value: [String: ConnorJSONValue]) {
        let view = AllocationUI.object(value,"view") ?? [:]; let root = AllocationUI.object(view,"allocation"); let currency = AllocationUI.text(view,"currency"); let reports = AllocationUI.rows(value,"reports"); let prior = root.map { AllocationUI.rows($0,"members") } ?? []; var goals = AllocationUI.rows(value,"goals")
        for member in prior where !goals.contains(where: { AllocationUI.text($0,"id") == AllocationUI.text(member,"goalId") }) { goals.append(["id": .string(AllocationUI.text(member,"goalId")),"revisionId": .string(AllocationUI.text(member,"goalRevisionId")),"name": .string("缺失目标 · " + AllocationUI.text(member,"goalId")),"status": .string("missing")]) }; let sortedGoals = goals.sorted { AllocationUI.text($0,"id") < AllocationUI.text($1,"id") }; let originalReport = AllocationUI.text(root,"reconciliationId"); let selectedReport = originalReport.isEmpty ? reports.first(where: { AllocationUI.text($0,"status") == "matched" }).map { AllocationUI.text($0,"id") } ?? reports.first.map { AllocationUI.text($0,"id") } ?? "" : originalReport
        self.original = root; self.currency = currency; self.expected = AllocationUI.text(root,"revisionId"); self.reports = reports; self.goals = sortedGoals; self.report = selectedReport
        for goal in sortedGoals { let id = AllocationUI.text(goal,"id"); let amount = prior.first(where: { AllocationUI.text($0,"goalId") == id }).map { AllocationUI.text($0,"amountMinor") } ?? "0"; amounts[id] = AllocationUI.money(amount,currency) }

    }
}
@MainActor struct AccountLedgerAllocationForm: View {
    @Bindable var model: AccountLedgerFeatureModel
    private let owner: String
    private let book: String
    private let account: String
    private let goalID: String?
    private var key: String { owner + "|" + book + "|" + account }
    private var current: Bool { model.runtime.contextStamp == owner && model.selectedBookID == book && model.selectedAllocationAccountID == account && model.selectedGoalID == goalID && model.section == "储蓄目标" && model.detailActive && model.form == "goal-allocation" }
    @State private var data: AllocationUI.Record = [:]
    @State private var draft: AccountLedgerAllocationDraft?
    @State private var failure: String?
    @State private var posting = false
    @State private var generation = 0
    @State private var historyOffset = 0
    init(model: AccountLedgerFeatureModel) { self.model = model; owner = model.runtime.contextStamp; book = model.selectedBookID ?? ""; account = model.selectedAllocationAccountID ?? ""; goalID = model.selectedGoalID }
    var body: some View {
        VStack(alignment: .leading,spacing: 12) {
            Button { if current { model.back() } } label: { Text("← 返回目标（保留草稿）").frame(minHeight: AllocationUI.height) }; Text("账户储蓄用途分配").font(.title2); Text("只记录资金用途，不转账、不创造资产。对账是用户保存的账面观察，不是机构实时余额或全部外部账单。")
            if let view = AllocationUI.object(data,"view"),let draft {
                Text("已记录占用：" + AllocationUI.money(AllocationUI.text(view,"recordedAllocationMinor"),draft.currency) + " " + draft.currency).font(.headline); Text("当前可分配：" + (view["availableMinor"] == .null ? "未知，需核对依据" : AllocationUI.money(AllocationUI.text(view,"availableMinor"),draft.currency) + " " + draft.currency)); if !AllocationUI.reasons(view).isEmpty { Text("当前依据：" + AllocationUI.reasons(view)) }
                if draft.expected != AllocationUI.text(AllocationUI.object(view,"allocation"),"revisionId") || AllocationUI.rows(data,"goals").contains(where: { g in draft.goals.contains { AllocationUI.text($0,"id") == AllocationUI.text(g,"id") && AllocationUI.text($0,"revisionId") != AllocationUI.text(g,"revisionId") } }) { Text("清单或目标版本已变化，草稿仍保留；请放弃草稿并重新读取后核对。") }
                Picker("操作",selection: Binding(get: { draft.action },set: { draft.action = $0 })) { Text("设置整份用途分配").tag("set"); Text("明确释放原有额度").tag("release") }.frame(minHeight: AllocationUI.height)
                if draft.action == "set" { Picker("实际保存的对账观察",selection: Binding(get: { draft.report },set: { draft.report = $0 })) { Text("请选择").tag(""); if !draft.report.isEmpty && !draft.reports.contains(where: { AllocationUI.text($0,"id") == draft.report }) { Text("缺失观察 · " + draft.report).tag(draft.report) }; ForEach(Array(draft.reports.enumerated()),id: \.offset) { _,r in Text(AllocationUI.text(r,"businessDate") + " · " + AllocationUI.text(r,"status") + " · " + AllocationUI.text(r,"id")).tag(AllocationUI.text(r,"id")) } }.frame(minHeight: AllocationUI.height) } else { Text("释放沿用原对账和原目标版本，不刷新旧余额。") }
                Text("分配金额（" + draft.currency + "），0表示不占用；释放只能减少原额度，不能新增或增加。")
                ForEach(Array(draft.goals.enumerated()),id: \.offset) { _,goal in let id = AllocationUI.text(goal,"id"); TextField(AllocationUI.text(goal,"name") + "（" + draft.currency + "）",text: Binding(get: { draft.amounts[id] ?? "0" },set: { draft.amounts[id] = $0 })).textFieldStyle(.roundedBorder).frame(minHeight: AllocationUI.height) }
                TextField("操作说明（释放必填）",text: Binding(get: { draft.reason },set: { draft.reason = $0 })).textFieldStyle(.roundedBorder).frame(minHeight: AllocationUI.height)
                Button { Task { await operate(draft,save: false) } } label: { Text("重新预览完整清单").frame(minHeight: AllocationUI.height) }
                if let preview = draft.preview { Text("原占用 " + AllocationUI.money(AllocationUI.text(preview,"recordedAllocationBeforeMinor"),draft.currency) + " → 本次占用 " + AllocationUI.money(AllocationUI.text(preview,"recordedAllocationAfterMinor"),draft.currency) + " " + draft.currency); Text("预览后可分配：" + (preview["availableAfterMinor"] == .null ? "未知，释放不刷新旧依据" : AllocationUI.money(AllocationUI.text(preview,"availableAfterMinor"),draft.currency) + " " + draft.currency)); Text(preview["canSubmit"] == .bool(true) ? "可提交；尚未保存。" : "暂不能提交：" + AllocationUI.reasons(preview)) }
                Button { Task { await operate(draft,save: true) } } label: { Text(posting ? "处理中…" : "提交这次预览").frame(minHeight: AllocationUI.height) }; Button { model.allocationDrafts.removeValue(forKey: key); self.draft = nil; Task { await load() } } label: { Text("放弃草稿并重新读取").frame(minHeight: AllocationUI.height) }
                let history = Array(AllocationUI.rows(data,"history").reversed()); Text("分配修订历史 · 共 \(history.count) 条").font(.headline); ForEach(Array(history.dropFirst(historyOffset).prefix(20).enumerated()),id: \.offset) { _,r in Text(AllocationUI.text(r,"revisionId") + " · " + (AllocationUI.text(r,"action") == "release" ? "明确释放" : "用途分配")) }; if historyOffset > 0 { Button { historyOffset = max(0,historyOffset-20) } label: { Text("较新修订").frame(minHeight: AllocationUI.height) } }; if historyOffset+20 < history.count { Button { historyOffset += 20 } label: { Text("较早修订").frame(minHeight: AllocationUI.height) } }
            } else { Text("正在读取账户分配…") }; if let failure { Text(failure).foregroundStyle(.red) }
        }.font(.system(size: 14)).disabled(posting || !current).task(id: model.dataRevision) { await load() }.onDisappear { generation &+= 1 }
    }
    private func load() async {
        guard current,!posting else { return }; generation &+= 1; let expected = generation; let service = model.runtime.service; let owner = owner,book = book,account = account
        do { let value = try await Task.detached { try service.store.inContext(expected: owner) { try service.store.transaction { () throws -> AllocationUI.Record in
            let view = try service.savingsAllocation(bookID: book,accountID: account); let goals = try service.store.list(collection: "finance_plans",bookID: book).filter { AllocationUI.text($0,"kind") == "savings_goal" && AllocationUI.text($0,"accountId") == account }; let reports = try service.store.list(collection: "finance_reports",bookID: book).filter { AllocationUI.text($0,"kind") == "reconciliation" && AllocationUI.text($0,"accountId") == account }.sorted { a,b in let x = AllocationUI.text(a,"businessDate"),y = AllocationUI.text(b,"businessDate"); return x == y ? AllocationUI.text(a,"id") < AllocationUI.text(b,"id") : x > y }; let id = "allocation_" + (try AccountLedgerSavingsAllocation.key(book: book,account: account)).prefix(24); let history = try service.store.history(collection: "finance_plans",id: id)
            return ["view": .object(view),"goals": .array(goals.map(ConnorJSONValue.object)),"reports": .array(reports.map(ConnorJSONValue.object)),"history": .array(history.map(ConnorJSONValue.object))]
        } } }.value; guard !Task.isCancelled,current,generation == expected else { return }; data = value; if let cached = model.allocationDrafts[key] { draft = cached } else { let fresh = AccountLedgerAllocationDraft(value: value); model.allocationDrafts[key] = fresh; draft = fresh }; failure = nil } catch { if current,generation == expected { failure = error.localizedDescription } }
    }
    private func operate(_ draft: AccountLedgerAllocationDraft,save: Bool) async {
        guard current,!posting else { return }; posting = true; let expected = generation; let service = model.runtime.service; let owner = owner,book = book,account = account; let action = draft.action,reason = draft.reason,parent = draft.expected
        do {
            let original = draft.original.map { AllocationUI.rows($0,"members") } ?? []; let prior = Dictionary(uniqueKeysWithValues: original.map { (AllocationUI.text($0,"goalId"),$0) }); var members: [AllocationUI.Record] = []
            for goal in draft.goals { let id = AllocationUI.text(goal,"id"); let amount = try AccountLedgerContract.parseBalance(draft.amounts[id] ?? "0",currency: draft.currency); guard try AccountLedgerContract.minor(amount) >= 0 else { throw AccountLedgerError.invalid("分配金额不能为负。") }; if amount == "0" { continue }; let revision = action == "release" ? prior[id].map { AllocationUI.text($0,"goalRevisionId") } ?? AllocationUI.text(goal,"revisionId") : AllocationUI.text(goal,"revisionId"); members.append(["goalId": .string(id),"goalRevisionId": .string(revision),"amountMinor": .string(amount)]) }
            let report = action == "release" ? AllocationUI.text(draft.original,"reconciliationId") : draft.report; let reportRevision = action == "release" ? AllocationUI.text(draft.original,"reconciliationRevisionId") : draft.reports.first(where: { AllocationUI.text($0,"id") == report }).map { AllocationUI.text($0,"revisionId") } ?? ""; let intent: AllocationUI.Record = ["action": .string(action),"members": .array(members.map(ConnorJSONValue.object)),"report": .string(report),"reportRevision": .string(reportRevision),"reason": .string(reason),"expectedRevision": .string(parent)]; let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]; let bytes = try encoder.encode(intent)
            if save { guard let preview = draft.preview,draft.previewIntent == bytes,preview["canSubmit"] == .bool(true) else { throw AccountLedgerError.invalid("请先预览当前完整清单，核对影响后再提交。") }; let basis = AllocationUI.text(preview,"basis"); var requestKey = bytes; requestKey.append(Data(basis.utf8)); let request = draft.requests[requestKey] ?? UUID().uuidString; draft.requests[requestKey] = request; let capturedMembers = members; _ = try await Task.detached { try Task.checkCancellation(); return try service.store.inContext(expected: owner) { try service.saveSavingsAllocation(bookID: book,accountID: account,action: action,reconciliationID: report,reconciliationRevisionID: reportRevision,members: capturedMembers,reason: reason,expectedRevisionID: parent,basis: basis,requestID: request) } }.value; guard !Task.isCancelled,current,generation == expected else { posting = false; return }; model.allocationDrafts.removeValue(forKey: key); self.draft = nil; posting = false; await load() }
            else { let capturedMembers = members; let preview = try await Task.detached { try Task.checkCancellation(); return try service.store.inContext(expected: owner) { try service.previewSavingsAllocation(bookID: book,accountID: account,action: action,reconciliationID: report,reconciliationRevisionID: reportRevision,members: capturedMembers,reason: reason) } }.value; guard !Task.isCancelled,current,generation == expected else { posting = false; return }; guard AllocationUI.text(preview,"expectedRevisionId") == parent else { throw AccountLedgerError.invalid("清单版本已变化，请放弃草稿并重新读取。") }; draft.preview = preview; draft.previewIntent = bytes }
            failure = nil
        } catch { if current,generation == expected { failure = error.localizedDescription } }; posting = false
    }
}
