import SwiftUI

struct ReportsView: View {
    let model: FinanceViewModel
    let journal: Journal
    let service: FinanceService
    @State private var month = ""

    var body: some View {
        List {
            if model.hidden {
                Text("显示金额后可查看月报。")
            } else {
                CSVExportView(service: service, journal: journal)
                Section("本机月报") {
                    TextField("月份 YYYY-MM", text: $month)
                    Button("生成预览") {
                        let inputs = MonthReport.Inputs(month: month, display: journal.ledger.currency)
                        Task { await model.prepareReport(inputs) }
                    }.frame(minHeight: 48)
                }
                PrivateQuestionSection(service: service, journal: journal, month: month)
                ForEach(journal.reports) { report in
                    DisclosureGroup(report.inputs.month + " · " + String(report.id.prefix(8))) {
                        ReportDetail(report: report, journal: journal)
                        Button("保留原版并重新计算") {
                            var inputs = report.inputs
                            inputs.previous = report.id
                            Task { await model.prepareReport(inputs) }
                        }.frame(minHeight: 48)
                    }
                }
            }
        }
    }
}

struct ReportDetail: View {
    let report: MonthReport
    let journal: Journal

    private func money(_ amount: Int64?) -> String {
        guard let amount else { return "数据不完整" }
        return report.currency.rawValue + " " + report.currency.display(amount)
    }

    @ViewBuilder var body: some View {
        Text(report.inputs.month + " · 统计版本 " + report.rulesVersion + " · " + report.timezone)
        LabeledContent("收入", value: money(report.statement.income))
        LabeledContent("净消费", value: money(report.statement.expense))
        LabeledContent("现金流", value: money(report.statement.cashFlow))
        LabeledContent("账面净资产", value: money(report.statement.netAssets))
        LabeledContent("估值净资产", value: money(report.portfolio.valuedNet))
        if report.inputs.display != report.currency, let closing = report.translatedClosing {
            LabeledContent("期末折算", value: report.inputs.display.rawValue + " " + report.inputs.display.display(closing))
        }
        ForEach(report.gaps, id: \.self) { gap in Text(gap) }
        if let prior = report.inputs.previous, let old = journal.history[prior]?.command.report,
           let changes = try? report.changes(since: old) {
            Text("变动流水 " + String(changes.count) + " 笔")
            LabeledContent("净消费变化", value: money(old.statement.expense) + " → " + money(report.statement.expense))
            LabeledContent("净资产变化", value: money(old.statement.netAssets) + " → " + money(report.statement.netAssets))
            ForEach(changes, id: \.self) { id in Text(id) }
        }
        if let current = try? journal.monthReport(report.inputs),
           current.evidence != report.evidence || current.gaps != report.gaps {
            Text("历史依据已变化，请重新计算。")
        }
        DisclosureGroup("截至月末的流水依据") {
            ForEach(report.evidence, id: \.posting.id) { row in
                Text(row.posting.business_date + " · " + row.posting.id)
                Text("版本 " + row.operation).font(.caption)
                ForEach(row.posting.entries.indices, id: \.self) { i in
                    let entry = row.posting.entries[i]
                    LabeledContent(entry.account, value: money(entry.amount))
                }
            }
        }
    }
}
