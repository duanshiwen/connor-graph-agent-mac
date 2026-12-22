import SwiftUI

private struct GoalInput: Identifiable {
    let id: String
    var name, target, amount, due: String

    init(_ goal: SavingsGoal?, currency: Currency) {
        id = goal?.id ?? financeID()
        name = goal?.name ?? ""
        target = goal.map { currency.display($0.target) } ?? ""
        amount = currency.display(goal?.allocated ?? 0)
        due = goal?.due ?? ""
    }

    func goal(_ currency: Currency) throws -> SavingsGoal {
        try SavingsGoal(id: id, name: name, target: currency.parse(target),
                        allocated: planningAmount(amount, currency), due: due)
    }
}

private func planningAmount(_ value: String, _ currency: Currency) throws -> Int64 {
    if value == "0" || value == currency.display(0) || (currency.scale == 2 && value == "0.0") { return 0 }
    return try currency.parse(value)
}

struct SavingsConfirmation: View {
    let model: FinanceViewModel
    let journal: Journal
    let revision: SavingsRevision

    var body: some View {
        Section("确认替换 · " + journal.accountLabel(revision.account)) {
            if let check = journal.history[revision.statement]?.command.reconciliation {
                LabeledContent("核对至 " + check.through, value: check.balance + " " + journal.ledger.currency.rawValue)
            }
            ForEach(revision.goals, id: \.id) { goal in
                VStack(alignment: .leading) {
                    LabeledContent(goal.name, value: model.money(goal.allocated))
                    Text("目标 " + model.money(goal.target) + " · " + goal.due).foregroundStyle(.secondary)
                }
            }
            LabeledContent("剩余可分配", value: model.money(revision.available))
            Text("仅保存本机目标和分配记录，不转账，也不改变消费与现金预测。")
        }
    }
}

struct VerifiedPlanningView: View {
    let model: FinanceViewModel
    let journal: Journal
    let service: FinanceService
    @State private var selected = ""

    private var checks: [Journal.Operation] {
        journal.history.values.filter { op in
            guard let check = op.command.reconciliation else { return false }
            return journal.liquid.contains(check.account) && !journal.archived.contains(check.account) && check.matches(journal)
        }.sorted { ($0.sequence ?? 0, $0.id) > ($1.sequence ?? 0, $1.id) }
    }

    var body: some View {
        let valid = checks
        List {
            Section("选择已核对的流动资产账户") {
                if valid.isEmpty {
                    Text("请先在「账户」中核对流动资产的账单余额并确认保存。")
                } else {
                    Picker("核对记录", selection: $selected) {
                        Text("请选择").tag("")
                        ForEach(valid, id: \.id) { op in
                            if let check = op.command.reconciliation {
                                Text(journal.accountLabel(check.account) + " · " + check.through + " · " + check.balance)
                                    .tag(op.command.requestID)
                            }
                        }
                    }.frame(minHeight: 48)
                }
            }
            if let check = valid.first(where: { $0.command.requestID == selected })?.command.reconciliation {
                PlanningEditor(model: model, journal: journal, service: service, statement: selected, check: check)
                    .id(selected)
            }
            ForEach(journal.liquid.sorted(), id: \.self) { account in
                let review = journal.savingsReview(account: account)
                if !review.history.isEmpty {
                    Section("分配历史 · " + journal.accountLabel(account)) {
                        if review.available == nil { Text("原核对记录已失效，请重新核对后再分配。") }
                        ForEach(review.history.reversed(), id: \.revision) { item in
                            DisclosureGroup("第 \(item.revision + 1) 条操作") {
                                ForEach(item.goals, id: \.id) { goal in
                                    LabeledContent(goal.name, value: model.money(goal.allocated))
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}

private struct PlanningEditor: View {
    let model: FinanceViewModel
    let journal: Journal
    let service: FinanceService
    let statement: String
    let check: Reconciliation
    @State private var additional=Set<String>()
    @State private var goals = [GoalInput]()
    @State private var through = ""
    @State private var income = "0"
    @State private var extra = "0"
    @State private var projection = [VerifiedMonth]()
    @State private var failure = ""
    @State private var running = false
    @State private var loaded = false
    private var currency: Currency { journal.ledger.currency }

    private func preview() {
        do {
            let command = try journal.savingsMutation(statement: statement, goals: goals.map { try $0.goal(currency) })
            failure = ""
            Task { await model.preparePlanning(command) }
        } catch {
            failure = "请检查目标名称、金额、截止日和可分配余额。"
        }
    }

    private func calculate() async {
        guard !running else { return }
        running = true
        defer { running = false }
        projection = []
        failure = ""
        do {
            let result = try await service.verifiedForecast(statements:[statement]+additional.sorted(), through: through,
                                                            income: planningAmount(income, currency),
                                                            extra: planningAmount(extra, currency))
            guard !model.hidden, !model.locked else { return }
            projection = result
        } catch {
            failure = "请检查月末日期、金额、核对记录和计划付款关联。"
        }
    }

    var body: some View {
        Section("储蓄目标 · " + currency.rawValue) {
            Text("此处按账户整体更新。将分配改为 0 可释放金额。")
            ForEach($goals) { $goal in
                VStack(alignment: .leading) {
                    TextField("目标名称", text: $goal.name)
                    TextField("目标金额", text: $goal.target)
                    TextField("已分配金额", text: $goal.amount)
                    TextField("截止日期 YYYY-MM-DD", text: $goal.due)
                    Button("释放分配") { goal.amount = "0" }.buttonStyle(.borderless).frame(minHeight: 48)
                }
            }
            Button("添加目标") { goals.append(GoalInput(nil, currency: currency)) }.frame(minHeight: 48)
            Button("预览分配") { preview() }.frame(minHeight: 48).disabled(goals.isEmpty || model.busy)
        }
        .onAppear {
            guard !loaded else { return }
            let versions = journal.savingsReview(account: check.account).history
            goals = (versions.last?.goals ?? []).map { GoalInput($0, currency: currency) }
            loaded = true
        }
        Section("从 " + check.through + " 次日起预测") {
            Text("可合并同日已核对账户。假设收支每月合计只算一次，已付和跳过的计划不再扣除。储蓄仍只针对主账户。")
            ForEach(journal.liquid.sorted(),id:\.self) { code in
                if code != check.account,!journal.archived.contains(code),
                   let receipt=journal.history.values.filter({ op in
                       guard let r=op.command.reconciliation else { return false }
                       return r.account==code && r.through==check.through && r.matches(journal)
                   }).max(by:{ ($0.sequence ?? 0)<($1.sequence ?? 0) }) {
                    let id=receipt.command.requestID
                    Toggle("合并 "+journal.accountLabel(code),isOn:Binding(get:{ additional.contains(id) },set:{ enabled in
                        if enabled { additional.insert(id) } else { additional.remove(id) }
                    })).frame(minHeight:48)
                }
            }
            TextField("预测至月末 YYYY-MM-DD", text: $through)
            TextField("每月假设收入", text: $income)
            TextField("每月计划外支出", text: $extra)
            Button("计算月末余额") { Task { await calculate() } }.frame(minHeight: 48)
        }
        .disabled(running)
        .onChange(of:additional) { _,_ in projection=[] }
        .onChange(of:journal.history.count) { _,_ in additional=[];projection=[] }
        .onChange(of: [through,income,extra]) { _, _ in projection = [] }
        if !failure.isEmpty { Text(failure).foregroundStyle(.secondary) }
        if !projection.isEmpty {
            Section("月末余额") {
                if let first = projection.first(where: { $0.closing < 0 }) {
                    Text("首次出现缺口 · " + first.through)
                }
                ForEach(projection, id: \.through) { month in
                    DisclosureGroup(month.through + " · " + model.money(month.closing)) {
                        LabeledContent("假设收入", value: model.money(month.income))
                        LabeledContent("计划外支出", value: model.money(month.extra))
                        LabeledContent("当月未付", value: model.money(month.unpaid))
                        ForEach(month.contributions.indices, id: \.self) { i in
                            let item = month.contributions[i]
                            let due = item.occurrence
                            let state = due.skipped ? "已跳过" : due.unpaid ? "未付" : "已付"
                            LabeledContent(journal.accountLabel(item.funding)+" · "+journal.accountLabel(item.target) + " · " + state, value: model.money(item.minor))
                            Text("原定 " + due.id.original + " · 到期 " + due.due)
                        }
                    }
                }
            }
        }
    }
}
