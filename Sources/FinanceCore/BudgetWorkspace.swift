import SwiftUI

struct BudgetDetails: View {
    let model: FinanceViewModel
    let journal: Journal
    let plan: BudgetPlan
    var body: some View {
        Text(plan.category == "*" ? "总预算" : plan.category)
        Text((plan.carry ? "正余额结转" : "不结转") + " · 提醒阈值 \(plan.threshold)%")
        if let rows = try? plan.rows(in: journal.ledger) {
            ForEach(rows.indices, id: \.self) { index in
                let row = rows[index]
                DisclosureGroup(row.month + (row.hit ? " · 已达阈值" : "") + " · 剩余 " + model.money(row.remaining)) {
                    LabeledContent("限额", value: model.money(Int64(plan.limits[index])))
                    LabeledContent("可用额度", value: model.money(row.available))
                    LabeledContent("净用量", value: model.money(row.spent))
                    ForEach(row.ids, id: \.self) { id in
                        Text("流水 " + id)
                    }
                }
            }
        } else {
            Text("无法重算，请检查费用科目和金额范围。")
        }
    }
}

struct BudgetWorkspace: View {
    let model: FinanceViewModel
    let journal: Journal
    @State private var id = financeID()
    @State private var parent: String?
    @State private var category = "*"
    @State private var month = ""
    @State private var limits = [""]
    @State private var carry = false
    @State private var threshold = 80

    private var plan: BudgetPlan? {
        guard let amounts = try? limits.map({ String(try journal.ledger.currency.parse($0)) }) else { return nil }
        let value = BudgetPlan(id: id, category: category, from: month + "-01", limits: amounts, carry: carry, threshold: threshold)
        return (try? value.budget()) == nil ? nil : value
    }

    private func load(_ plan: BudgetPlan?, request: String?) {
        parent = request
        id = plan?.id ?? financeID()
        month = plan.map { String($0.from.prefix(7)) } ?? ""
        category = plan?.category ?? "*"
        limits = plan?.limits.map { Int64($0).map(journal.ledger.currency.display) ?? "" } ?? [""]
        carry = plan?.carry ?? false
        threshold = plan?.threshold ?? 80
    }

    var body: some View {
        List {
            if model.hidden {
                Text("显示金额后可查看预算。")
            } else {
                Section(parent == nil ? "新预算" : "修改预算") {
                    Picker("范围", selection: $category) {
                        Text("总预算").tag("*")
                        ForEach(journal.ledger.accounts.filter { $0.value == .expense && $0.key != "*" }.keys.sorted(), id: \.self) {
                            Text($0).tag($0)
                        }
                    }.disabled(parent != nil)
                    TextField("起始月份 YYYY-MM", text: $month).disabled(parent != nil)
                    ForEach(limits.indices, id: \.self) { i in
                        TextField("第 \(i + 1) 个月限额 · " + journal.ledger.currency.rawValue, text: Binding(
                            get: { limits.indices.contains(i) ? limits[i] : "" },
                            set: { if limits.indices.contains(i) { limits[i] = $0 } }
                        ))
                    }
                    if parent == nil {
                        Button("再加一个月") { limits.append(limits.last ?? "") }.disabled(limits.count >= 120).frame(minHeight: 48)
                        Button("移除末月") { if limits.count > 1 { limits.removeLast() } }.disabled(limits.count <= 1).frame(minHeight: 48)
                    }
                    Toggle("结转上月正余额", isOn: $carry)
                    Stepper("提醒阈值 \(threshold)%", value: $threshold, in: 1...100)
                    Button("预览各月预算") {
                        guard let plan else { return }
                        let head = parent, revision = journal.history.count
                        Task { await model.prepareBudget(plan, parent: head, revision: revision) }
                    }.disabled(plan == nil).frame(minHeight: 48)
                    Button("重新填写新预算") { load(nil, request: nil) }.frame(minHeight: 48)
                }
                history
            }
        }
    }

    private var history: some View {
        Section("历史版本 · 按当前流水重算") {
            ForEach((journal.budgetRequests ?? [:]).keys.sorted(), id: \.self) { key in
                ForEach(journal.budgetHistory(key).reversed(), id: \.id) { op in
                    if let budget = op.command.budget?.budget {
                        let title = (budget.expense ?? "总预算") + " · " + budget.firstMonth
                        DisclosureGroup(title + " · 版本 " + String(op.sequence ?? 0)) {
                            if let saved = budget.plan {
                                BudgetDetails(model: model, journal: journal, plan: saved)
                                if journal.budgetRequests?[key] == op.command.requestID {
                                    Button("修改最新预算") { load(saved, request: op.command.requestID) }.frame(minHeight: 48)
                                }
                            } else if let remaining = try? budget.remaining(in: journal) {
                                ForEach(remaining.indices, id: \.self) { index in
                                    LabeledContent("第 \(index + 1) 个月剩余", value: model.money(remaining[index]))
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}
