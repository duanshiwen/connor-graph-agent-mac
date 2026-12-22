import SwiftUI
import UniformTypeIdentifiers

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
                    RateSelection(model: model, base: journal.ledger.currency, month: month)
                }
                PrivateQuestionSection(service: service, journal: journal, month: month)
                #if FINANCE_ISOLATED_TESTS
                PeriodReportView(service:service,journal:journal,access:model.entityAccess)
                SummaryInferenceView(service:service,journal:journal)
                DetailInferenceView(service:service,model:model,journal:journal)
                #endif
                ForEach(journal.reports) { report in
                    DisclosureGroup(report.inputs.month + " · " + String(report.id.prefix(8))) {
                        ReportDetail(report: report, journal: journal)
                        if report.currency != report.inputs.display, report.translation != nil {
                            FXQuestionView(service:service,journal:journal,report:report)
                        }
                        DisclosureGroup("改用新币种或汇率另存") {
                            Text("沿用本版月份，按当前流水和月末持仓重新计算。原版保留。")
                            RateSelection(model:model,base:journal.ledger.currency,month:report.inputs.month,previous:report)
                        }
                        Button("保留原版并重新计算") {
                            var inputs = report.inputsForRecalculation(in: journal)
                            inputs.previous = report.id
                            Task { await model.prepareReport(inputs) }
                        }.frame(minHeight: 48)
                    }
                }
            }
        }
    }
}

private struct FXQuestionView: View {
    let service:FinanceService
    let journal:Journal
    let report:MonthReport
    @State private var metric = MonthReport.FXMetric.difference
    @State private var answer = ""
    @State private var generation = UUID()
    @Environment(\.scenePhase) private var phase
    private func clear() { generation = UUID(); answer = "" }

    var body: some View {
        Picker("本版私密问答", selection:$metric) {
            ForEach(MonthReport.FXMetric.allCases,id:\.self) { item in
                Text(item.rawValue + (report.explain(item) == nil ? "（缺项）" : "")).tag(item)
            }
        }.onChange(of:metric) { clear() }
        Button("仅授权本次本机核对所选金额") {
            clear()
            let token = generation, selection = metric
            Task { @MainActor in
                do {
                    let grant = try await service.authorizeFXFromNativeView(report,revision:journal.history.count,metric:selection)
                    guard generation == token, phase == .active else { return }
                    let detail = try await service.oneTimeFXAnswer(grant)
                    if generation == token, phase == .active { answer = detail }
                } catch {
                    if generation == token { answer = "本次核对未完成，请重新查看已保存的月报。" }
                }
            }
        }.frame(minHeight:48).disabled(report.explain(metric) == nil).onDisappear { clear() }
            .onChange(of:phase) { clear() }.onChange(of:journal.history.count) { clear() }
        if !answer.isEmpty { Text(answer).privacySensitive() }
    }
}

struct ReportDetail: View {
    let report: MonthReport
    let journal: Journal

    private func money(_ amount: Int64?) -> String {
        guard let amount else { return "数据不完整" }
        return report.currency.rawValue + " " + report.currency.display(amount)
    }

    private func translated(_ amount: Int64?) -> String {
        guard let amount else { return "数据不完整" }
        return report.inputs.display.rawValue + " " + report.inputs.display.display(amount)
    }

    @ViewBuilder var body: some View {
        Text(report.inputs.month + " · 统计版本 " + report.rulesVersion + " · " + report.timezone)
        LabeledContent("收入", value: money(report.statement.income))
        LabeledContent("净消费", value: money(report.statement.expense))
        LabeledContent("现金流", value: money(report.statement.cashFlow))
        LabeledContent("账面净资产", value: money(report.statement.netAssets))
        LabeledContent("估值净资产", value: money(report.portfolio.valuedNet))
        if !report.portfolio.values.isEmpty {
            DisclosureGroup("持仓估值依据 · 原币") {
                Text("期末以市值替换剩余成本。已实现损益和股息已记入账面，不再加计。")
                ForEach(report.portfolio.values, id: \.key) { position in
                    Text(position.key.account + " · " + position.key.instrument)
                    LabeledContent("剩余成本", value: money(position.cost))
                    LabeledContent("市值", value: money(position.market))
                    LabeledContent("未实现损益", value: money(position.unrealized))
                    LabeledContent("累计已实现损益", value: money(position.realized))
                    LabeledContent("累计股息", value: money(position.dividends))
                    if let price = report.inputs.holdings.first(where: { $0.key == position.key })?.price {
                        Text(price.date + " · " + money(price.minor) + " · " + price.source)
                    }
                }
            }
        }
        if let fx = report.translation, report.inputs.display != report.currency {
            LabeledContent("折算收入", value: translated(fx.income))
            LabeledContent("折算净消费", value: translated(fx.expense))
            LabeledContent("折算期初", value: translated(fx.opening))
            LabeledContent("账面变动", value: translated(fx.bookChange))
            LabeledContent("估值变动", value: translated(fx.valuation))
            LabeledContent("折算差额", value: translated(fx.difference))
            DisclosureGroup("汇率依据") {
                ForEach(report.inputs.dailyRates ?? [], id: \.date) { quote in
                    Text("\(quote.date) · \(quote.from.rawValue)/\(quote.to.rawValue) · \(quote.rate) · \(quote.source)" +
                         (quote.confirmedPrior ? " · 已确认可沿用此前最近值" : ""))
                }
            }
        }
        if report.inputs.display != report.currency, let closing = report.translatedClosing {
            LabeledContent("期末折算", value: report.inputs.display.rawValue + " " + report.inputs.display.display(closing))
        }
        ForEach(report.gaps, id: \.self) { gap in Text(gap) }
        if let prior = report.inputs.previous, let old = journal.history[prior]?.command.report,
           let changes = try? report.changes(since: old) {
            if old.inputs.display != report.inputs.display {
                Text("报告币种已变更。以下金额按账本币种 " + report.currency.rawValue + " 比较。")
            }
            Text("变动流水 " + String(changes.count) + " 笔")
            LabeledContent("净消费变化", value: money(old.statement.expense) + " → " + money(report.statement.expense))
            LabeledContent("净资产变化", value: money(old.statement.netAssets) + " → " + money(report.statement.netAssets))
            ForEach(changes, id: \.self) { id in Text(id) }
        }
        if let current = try? journal.monthReport(report.inputsForRecalculation(in: journal)),
           current.evidence != report.evidence || current.gaps != report.gaps ||
           current.portfolio != report.portfolio || current.inputs.holdings != report.inputs.holdings {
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
