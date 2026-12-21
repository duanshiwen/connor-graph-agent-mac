import SwiftUI

private extension CashScenario.Item.Kind {
    var title: String {
        switch self {
        case .income: "收入"
        case .expense: "支出"
        case .repayment: "还款"
        case .extra: "额外支出"
        case .transfer: "内部转账"
        case .allocation: "目标分配"
        }
    }
}

struct CashScenarioDetail: View {
    let value: CashScenario
    let model: FinanceViewModel

    var body: some View {
        if let projection = try? value.project() {
            Text(value.name).font(.headline)
            LabeledContent("手工期初", value: model.money(Int64(value.opening)))
            Text(projection.firstShortfall.map { "第 \($0) 个月首次出现缺口" } ?? "测算期内月末均无缺口")
            ForEach(value.months.indices, id: \.self) { i in
                DisclosureGroup("第 \(i + 1) 个月末 · " + model.money(projection.balances[i])) {
                    ForEach(value.months[i], id: \.id) { item in
                        LabeledContent(item.kind.title + (item.settled ? " · 已结算" : ""), value: model.money(Int64(item.amount)))
                    }
                }
            }
        }
    }
}

struct CashScenarioView: View {
    let model: FinanceViewModel
    let journal: Journal
    @State private var id = financeID()
    @State private var parent: String?
    @State private var name = ""
    @State private var opening = ""
    @State private var verified = false
    @State private var months: [[CashScenario.Item]] = [[]]
    @State private var month = 0
    @State private var kind = CashScenario.Item.Kind.expense
    @State private var amount = ""
    @State private var settled = false
    @State private var reference: CashScenario?

    private var currency: Currency { journal.ledger.currency }
    private var scenario: CashScenario? {
        let negative = opening.hasPrefix("-")
        let raw = negative ? String(opening.dropFirst()) : opening
        let minor: Int64
        if !negative && (raw == "0" || raw == currency.display(0)) { minor = 0 }
        else if let n = try? currency.parse(raw) { minor = negative ? -n : n }
        else { return nil }
        let value = CashScenario(id: id, name: name, currency: currency, opening: String(minor),
                                 verified: verified, months: months)
        return (try? value.project()) == nil ? nil : value
    }

    private func load(_ value: CashScenario?, head: String?) {
        id = value?.id ?? financeID()
        parent = head
        name = value?.name ?? ""
        opening = value.flatMap { Int64($0.opening) }.map(currency.display) ?? ""
        verified = false
        month = 0
        months = value?.months ?? [[]]
        amount = ""
        settled = false
    }

    var body: some View {
        List {
            if model.hidden {
                Text("显示金额后可测算现金情景。")
            } else {
                Section("本机测算 · " + currency.rawValue) {
                    TextField("情景名称", text: $name)
                    TextField("期初余额", text: $opening).onChange(of: opening) { _, _ in verified = false }
                    Toggle("我已检查手工输入的期初金额", isOn: $verified)
                    Text("这里仅做假设测算。使用账户核对结果和付款计划，请打开「储蓄与现金预测」。")
                    Text("已结算项目、内部转账和目标分配不计入测算。")
                    Button("新建空白情景") { load(nil, head: nil) }.frame(minHeight: 48)
                }
                items
                if let value = scenario {
                    Section("月末预测") {
                        CashScenarioDetail(value: value, model: model)
                        if let reference {
                            Text("相对「\(reference.name)」的变化")
                            if let delta = try? reference.difference(to: value) {
                                ForEach(delta.indices, id: \.self) { i in
                                    LabeledContent("第 \(i + 1) 个月", value: model.money(delta[i]))
                                }
                            } else { Text("请核对两份情景的币种、月份数量和金额范围。") }
                        }
                        Button("预览保存") { Task { await model.prepareScenario(value, parent: parent) } }
                            .disabled(!amount.isEmpty).frame(minHeight: 48)
                    }
                } else { Text("请填写名称、核对期初余额并检查金额范围。") }
                history
            }
        }
    }

    private var items: some View {
        Section("每月项目") {
            Picker("月份", selection: $month) {
                ForEach(months.indices, id: \.self) { i in Text("第 \(i + 1) 个月").tag(i) }
            }
            Button("增加一个月") { months.append([]); month = months.count - 1 }
                .disabled(months.count >= 120).frame(minHeight: 48)
            Picker("项目", selection: $kind) {
                ForEach(CashScenario.Item.Kind.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            TextField("正数金额", text: $amount)
            Toggle("已结算", isOn: $settled)
            Button("添加到当月") {
                guard let n = try? currency.parse(amount), months.indices.contains(month) else { return }
                months[month].append(.init(id: financeID(), kind: kind, amount: String(n), settled: settled))
                amount = ""
                settled = false
            }.disabled((try? currency.parse(amount)) == nil || months.reduce(0) { $0 + $1.count } >= 10000)
                .frame(minHeight: 48)
            if months.indices.contains(month) {
                ForEach(months[month], id: \.id) { item in
                    Button("移除 · " + item.kind.title + " " + model.money(Int64(item.amount))) {
                        guard months.indices.contains(month) else { return }
                        months[month].removeAll { $0.id == item.id }
                    }.frame(minHeight: 48)
                }
            }
        }
    }

    private var history: some View {
        Section("已保存的版本") {
            ForEach((journal.scenarioHeads ?? [:]).keys.sorted(), id: \.self) { scenarioID in
                ForEach(journal.scenarioHistory(scenarioID).reversed(), id: \.id) { operation in
                    if let value = operation.command.scenario?.scenario {
                        DisclosureGroup(value.name + " · 版本 " + String(operation.sequence ?? 0)) {
                            CashScenarioDetail(value: value, model: model)
                            Button("设为比较基准") { reference = value }.frame(minHeight: 48)
                            if journal.scenarioHeads?[scenarioID] == operation.id {
                                Button("修改此情景") { load(value, head: operation.id) }.frame(minHeight: 48)
                            }
                        }
                    }
                }
            }
        }
    }
}
