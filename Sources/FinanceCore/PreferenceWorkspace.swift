import SwiftUI

struct PreferenceDetails: View {
    let value: BookPreferences
    var body: some View {
        LabeledContent("趋势初始粒度", value: value.grain == .day ? "日" : "周")
        Text("共 \(value.rules.count) 条规则 · 数字越小优先级越高")
        if let category=value.suggestedCategory { Text("新支出建议分类 "+category) }
        if let id=value.suggestedTag,let tag=value.labels?.items.first(where:{ $0.id==id }) { Text("新支出建议标签 "+tag.name) }
        if let parents=value.parents {
            ForEach(parents.keys.sorted(),id:\.self) { code in
                Text(code+" · 上级 "+(parents[code] ?? "顶层"))
            }
        }
        if let labels=value.labels {
            ForEach(labels.items) { tag in
                DisclosureGroup(tag.name+(tag.archived ? "（归档）":"")) {
                    ForEach(labels.links.filter { $0.label==tag.id },id:\.transaction) { link in
                        Text(link.transaction+" · 版本 "+link.version)
                    }
                }
            }
        }
        ForEach(value.rules.sorted { $0.priority < $1.priority }) { rule in
            VStack(alignment: .leading) {
                Text("\(rule.priority) · " + (rule.enabled ? "启用" : "禁用"))
                Text(verbatim: "「" + rule.merchant + "」")
                Text((rule.funding == "*" ? "全部账户" : rule.funding) + " → " + rule.category)
            }
        }
    }
}

private struct CategoryParentEditor:View {
    let model:FinanceViewModel
    let journal:Journal
    @State private var child=""
    @State private var destination=""

    private var categories:[String] {
        journal.ledger.accounts.filter {
            ($0.value == .expense || $0.value == .income) && !journal.archived.contains($0.key)
        }.keys.sorted()
    }
    private var targets:[String] {
        categories.filter { $0 != child && journal.ledger.accounts[$0]==journal.ledger.accounts[child] }
    }
    var body:some View {
        Section("收支分类层级") {
            Picker("要调整的分类",selection:$child) {
                Text("请选择").tag("")
                ForEach(categories,id:\.self) { code in Text(code).tag(code) }
            }.onChange(of:child) { _ in destination=journal.preferences.parents?[child] ?? "" }
            if !child.isEmpty {
                Text("当前上级 "+(journal.preferences.parents?[child] ?? "顶层"))
                Picker("新上级",selection:$destination) {
                    Text("顶层").tag("")
                    ForEach(targets,id:\.self) { code in Text(code).tag(code) }
                }
                Button("预览层级调整") {
                    var value=journal.preferences
                    var map=value.parents ?? [:]
                    map[child]=destination.isEmpty ? nil:destination
                    value.parents=map
                    let draft=value
                    Task { await model.preparePreferences(draft,parent:journal.preferenceHistory.first?.id,book:journal.bookID) }
                }.disabled((journal.preferences.parents?[child] ?? "")==destination).frame(minHeight:48)
                Text("仅修改本机展示层级，原流水和已保存报告保持不变。")
            }
        }
    }
}

private struct LabelEditor:View {
    let model:FinanceViewModel
    let journal:Journal
    @State private var name=""
    @State private var selected=""
    @State private var transaction=""

    private func preview(_ labels:BookPreferences.Labels) {
        var value=journal.preferences
        value.labels=labels
        if let id=value.suggestedTag,labels.items.contains(where:{ $0.id==id && $0.archived }) { value.suggestedTag=nil }
        let snapshot=value
        Task { await model.preparePreferences(snapshot,parent:journal.preferenceHistory.first?.id,book:journal.bookID) }
    }

    var body:some View {
        let labels=journal.preferences.labels ?? .init()
        Section("本机标签 · 每次单独确认一项") {
            TextField("新标签名称",text:$name)
            Button("预览新增标签") {
                var next=labels
                next.items.append(.init(name:name.trimmingCharacters(in:.whitespacesAndNewlines).precomposedStringWithCanonicalMapping))
                preview(next)
            }.disabled(name.isEmpty || labels.items.count>=256).frame(minHeight:48)
            Picker("标签",selection:$selected) {
                Text("请选择").tag("")
                ForEach(labels.items) { item in Text(item.name+(item.archived ? "（已归档）":"")).tag(item.id) }
            }
            if let index=labels.items.firstIndex(where:{ $0.id==selected }) {
                Button(labels.items[index].archived ? "预览启用":"预览归档") {
                    var next=labels
                    next.items[index].archived.toggle()
                    preview(next)
                }.frame(minHeight:48)
                Picker("有效流水",selection:$transaction) {
                    Text("请选择").tag("")
                    ForEach(journal.ledger.transactions) { item in
                        Text(item.business_date+" · "+item.id).tag(item.id)
                    }
                }
                if !labels.items[index].archived,let version=journal.heads[transaction],
                   journal.ledger.transactions.contains(where:{ $0.id==transaction }) {
                    Button("预览关联当前版本") {
                        var next=labels
                        next.links.removeAll { $0.label==selected && $0.transaction==transaction }
                        next.links.append(.init(label:selected,transaction:transaction,version:version))
                        preview(next)
                    }.frame(minHeight:48)
                }
                ForEach(labels.links.filter { $0.label==selected },id:\.transaction) { link in
                    let current=journal.heads[link.transaction]==link.version
                    Text(link.transaction+(current ? " · 当前版本":" · 旧版待核对"))
                    Button("预览解除关联") {
                        var next=labels
                        next.links.removeAll { $0==link }
                        preview(next)
                    }.frame(minHeight:48)
                }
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
                CategoryParentEditor(model:model,journal:journal).id("category-"+(journal.preferenceHistory.first?.id ?? ""))
                LabelEditor(model:model,journal:journal).id(journal.preferenceHistory.first?.id)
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
                if value.suggestedTag != nil || value.suggestedCategory != nil {
                    Button("清除新支出提示，预览后生效") {
                        value.suggestedTag=nil
                        value.suggestedCategory=nil
                    }.frame(minHeight:48)
                }
                Button("预览全部设置") {
                    let draft = value, head = parent
                    Task { await model.preparePreferences(draft, parent: head, book: journal.bookID) }
                }.frame(minHeight: 48)
                .onChange(of:journal.preferenceHistory.first?.id) { _ in
                    value=journal.preferences
                    parent=journal.preferenceHistory.first?.id
                }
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
