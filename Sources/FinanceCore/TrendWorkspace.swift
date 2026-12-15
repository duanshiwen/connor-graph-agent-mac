import SwiftUI

struct TrendWorkspace: View {
    let model: FinanceViewModel
    let journal: Journal
    @State private var from = ""
    @State private var until = ""
    @State private var weekly: Bool
    @State private var report: TrendSnapshot?
    @State private var failed = false

    init(model: FinanceViewModel, journal: Journal) {
        self.model = model
        self.journal = journal
        _weekly = State(initialValue: journal.preferences.grain == .week)
    }

    var body: some View {
        List {
            if model.hidden {
                Text("显示金额后可查看趋势。")
            } else {
                Section("业务日期 · 最多 366 天") {
                    TextField("开始日 YYYY-MM-DD", text: $from)
                    TextField("截止日（不含） YYYY-MM-DD", text: $until)
                    Button("查看收支") {
                        report = try? TrendSnapshot(ledger: journal.ledger, from: from, until: until)
                        failed = report == nil
                    }.frame(minHeight: 48)
                    if failed { Text("无法生成趋势，请检查日期范围和账本金额。") }
                }
                if let report {
                    Section("分类净额 · 占同类正净额合计的比例") {
                        Text("退款按退款日扣减。非正净额不计算占比，百分比向下保留两位小数。")
                        ForEach(report.categories, id: \.name) { item in
                            let label = (item.kind == .income ? "收入 · " : "支出 · ") + item.name
                            let share = item.basisPoints.map { String(format: "%d.%02d%%", $0 / 100, $0 % 100) } ?? "—"
                            DisclosureGroup(label + " · " + model.money(item.amount) + " · " + share) {
                                sources(item.sources)
                            }
                        }
                    }
                    Section("收支趋势 · 周一开始，首尾仅统计所选日期") {
                        Picker("周期", selection: $weekly) {
                            Text("日").tag(false)
                            Text("周").tag(true)
                        }.pickerStyle(.segmented)
                        ForEach(weekly ? report.weekly : report.daily, id: \.start) { period in
                            DisclosureGroup {
                                sources(period.sources)
                            } label: {
                                VStack(alignment: .leading) {
                                    Text(period.start)
                                    Text("收入 " + model.money(period.income) + " · 支出 " + model.money(period.expense))
                                }.frame(minHeight: 48)
                            }
                        }
                    }
                }
            }
        }
        .onChange(of: [from, until]) { report = nil; failed = false }
        .onChange(of: journal.history.count) { report = nil }
        .onChange(of: model.hidden) { report = nil }
    }

    @ViewBuilder private func sources(_ postings: [Posting]) -> some View {
        if postings.isEmpty { Text("本期没有收支流水。") }
        ForEach(postings) { tx in
            DisclosureGroup(tx.business_date + " · " + tx.id) {
                ForEach(tx.entries.indices, id: \.self) { index in
                    let entry = tx.entries[index]
                    LabeledContent(entry.account + (entry.amount > 0 ? " · 借" : " · 贷"), value: model.money(abs(entry.amount)))
                }
            }
        }
    }
}
