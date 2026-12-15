import SwiftUI

struct PreferenceDetails: View {
    let value: BookPreferences
    var body: some View {
        LabeledContent("趋势初始粒度", value: value.grain == .day ? "日" : "周")
        Text("共 \(value.rules.count) 条规则 · 数字越小优先级越高")
        ForEach(value.rules.sorted { $0.priority < $1.priority }) { rule in
            VStack(alignment: .leading) {
                Text("\(rule.priority) · " + (rule.enabled ? "启用" : "禁用"))
                Text(verbatim: "「" + rule.merchant + "」")
                Text((rule.funding == "*" ? "全部账户" : rule.funding) + " → " + rule.category)
            }
        }
    }
}

struct PreferenceWorkspace: View {
    let model: FinanceViewModel
    let journal: Journal
    @State private var value: BookPreferences
    @State private var parent: String?

    init(model: FinanceViewModel, journal: Journal) {
        self.model = model
        self.journal = journal
        _value = State(initialValue: journal.preferences)
        _parent = State(initialValue: journal.preferenceHistory.first?.id)
    }

    private func accounts(_ kinds: [AccountKind]) -> [String] {
        journal.ledger.accounts.filter { kinds.contains($0.value) && !journal.archived.contains($0.key) }.keys.sorted()
    }

    var body: some View {
        List {
            if model.hidden {
                Text("显示金额后可管理本账本的规则。")
            } else {
                Section("仅当前账本 · 不写入通用记忆") {
                    Picker("趋势初始粒度", selection: $value.grain) {
                        Text("日").tag(BookPreferences.Grain.day)
                        Text("周").tag(BookPreferences.Grain.week)
                    }
                    Text("新支出按商户原文与账户匹配，优先级数字越小越先。建议需手动采用，不会修改历史流水。")
                }
                ForEach($value.rules) { rule in
                    Section("分类建议") {
                        TextField("商户原文", text: rule.merchant)
                        Picker("账户", selection: rule.funding) {
                            Text("全部账户").tag("*")
                            ForEach(accounts([.asset, .liability]), id: \.self) { Text($0).tag($0) }
                        }
                        Picker("建议分类", selection: rule.category) {
                            Text("请选择").tag("")
                            ForEach(accounts([.expense]), id: \.self) { Text($0).tag($0) }
                        }
                        TextField("优先级 1–9999", value: rule.priority, format: .number.grouping(.never))
                        Toggle("启用", isOn: rule.enabled)
                        Button("移除此规则") {
                            let id = rule.wrappedValue.id
                            value.rules.removeAll { $0.id == id }
                        }.frame(minHeight: 48)
                    }
                }
                Button("新增规则") {
                    let used = Set(value.rules.map(\.priority))
                    if let next = (1...9999).first(where: { !used.contains($0) }) {
                        value.rules.append(.init(priority: next))
                    }
                }.disabled(value.rules.count >= 256).frame(minHeight: 48)
                Button("预览全部设置") {
                    let draft = value, head = parent
                    Task { await model.preparePreferences(draft, parent: head, book: journal.bookID) }
                }.frame(minHeight: 48)
                Section("已确认版本") {
                    ForEach(journal.preferenceHistory, id: \.id) { op in
                        if let saved = op.command.preferences?.snapshot {
                            DisclosureGroup("版本 \(op.sequence ?? 0) · " + op.time.formatted()) {
                                PreferenceDetails(value: saved)
                            }
                        }
                    }
                }
            }
        }
    }
}
