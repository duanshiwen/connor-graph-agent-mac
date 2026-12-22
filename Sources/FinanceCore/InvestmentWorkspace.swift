import SwiftUI

private func actionLabel(_ kind: String) -> String {
    switch kind {
    case "buy": "买入"
    case "sell": "卖出"
    case "dividend": "股息"
    default: "报价"
    }
}

struct InvestmentConfirmation: View {
    let model: FinanceViewModel
    let journal: Journal
    let item: Investment
    let changes: [Revision]

    var body: some View {
        Section("核对投资记录") {
            if let source=item.source {
                Text("原件 "+source.original+" · 第 "+String(source.line)+" 行")
                Text("券商 "+source.broker+" · 单号 "+source.reference)
            }
            Text(journal.accountLabel(item.key.account) + " · " + item.key.instrument)
            if let event = item.trade {
                Text(event.date + " · " + actionLabel(event.kind.rawValue))
                Text("数量整数 " + event.units + " · 小数位 " + String(item.scale))
                LabeledContent("成交总额", value: model.money(Int64(event.gross)))
                LabeledContent("费用", value: model.money(Int64(event.fee)))
                ForEach(changes.first?.replacement?.entries ?? [], id: \.account) { line in
                    let income = line.account == item.income
                    LabeledContent(journal.accountLabel(line.account) + (income ? " · 收益变化" : " · 余额变化"),
                                   value: model.money(income ? -line.amount : line.amount))
                }
            }
            if let price = item.quote {
                Text(price.date + " · " + price.source)
                LabeledContent("每份报价", value: model.money(price.minor))
                Text(price.confirmedPrior ? "已同意后续估值沿用此价" : "仅当日估值")
            }
            Text("仅记录本机已发生成交或报价，不会下单。确认后普通流水编辑不能更改成交。")
        }
    }
}

struct InvestmentWorkspace: View {
    let model: FinanceViewModel
    let journal: Journal
    let service: FinanceService
    @State private var document = ""
    @State private var files = [String]()
    @State private var line = "2"
    @State private var account = ""
    @State private var cash = ""
    @State private var income = ""
    @State private var instrument = ""
    @State private var kind = "buy"
    @State private var day = ""
    @State private var scale = "0"
    @State private var units = ""
    @State private var gross = ""
    @State private var fee = "0"
    @State private var source = ""
    @State private var carry = false
    @State private var error = ""

    private func picker(_ title: String, _ selection: Binding<String>, _ ids: [String]) -> some View {
        Picker(title, selection: selection) {
            Text("请选择").tag("")
            ForEach(ids.sorted(), id: \.self) { Text(journal.accountLabel($0)).tag($0) }
        }
    }

    private func preview() {
        do {
            guard let decimals = Int(scale) else { throw FinanceError.invalid }
            let key = HoldingKey(account: account, instrument: instrument, currency: journal.ledger.currency)
            let parent = journal.history.values.filter { $0.command.investment?.key == key }
                .max { ($0.sequence ?? 0) < ($1.sequence ?? 0) }?.id
            let request = financeID()
            let trade = Trade.Kind(rawValue: kind).map {
                Trade(id: request, date: day, kind: $0, units: $0 == .dividend ? "0" : units, gross: gross, fee: fee)
            }
            let price = kind == "price" ? Holding.Price(date: day, source: source, minor: Int64(gross) ?? 0,
                                                         confirmedPrior: carry) : nil
            let item = Investment(key: key, scale: decimals, cash: cash, income: income,
                                  trade: trade, quote: price, parent: parent)
            let command = try journal.investmentMutation(item, request: request)
            error = ""
            Task { await model.preparePlanning(command) }
        } catch { self.error = "请核对账户、成交顺序、数量小数位和可卖份额。" }
    }

    var body: some View {
        let active = journal.ledger.accounts.filter { !journal.archived.contains($0.key) }
        Section("本机投资记录") {
            TextField("日期 YYYY-MM-DD", text: $day)
            picker("持仓成本账户", $account, active.filter { $0.value == .asset && !journal.liquid.contains($0.key) }.map(\.key))
            picker("结算账户", $cash, active.filter { $0.value == .asset && !journal.unknown.contains($0.key) }.map(\.key))
            picker("投资收益", $income, active.filter { $0.value == .income }.map(\.key))
            DisclosureGroup("从已保存的交易 CSV 原件逐行核对") {
                Text("仅支持账本币种。成交、股息、报价分行，金额用最小单位，汇率留空。最多 500 条记录。")
                Text(FillSource.header)
                Button("加载本机原件") {
                    Task {
                        document=""
                        files=(try? await service.originalIDs()) ?? []
                    }
                }.frame(minHeight:48)
                Picker("交易原件",selection:$document) {
                    Text("请选择").tag("")
                    ForEach(files,id:\.self) { Text($0).tag($0) }
                }
                TextField("文件行号，表头为第 1 行",text:$line)
                Button("按原件行预览投资记录") {
                    Task {
                        do {
                            guard let row=Int(line) else { throw FinanceError.invalid }
                            let command=try await service.selectedTrade(document,line:row,account:account,cash:cash,income:income)
                            error=""
                            await model.preparePlanning(command)
                        } catch { self.error="请核对原件格式、币种、行号、账户和券商单号。" }
                    }
                }.disabled(document.isEmpty || model.busy).frame(minHeight:48)
            }
            TextField("标的代码", text: $instrument)
            Picker("记录类型", selection: $kind) {
                ForEach(["buy","sell","dividend","price"], id: \.self) { Text(actionLabel($0)).tag($0) }
            }
            TextField("数量小数位", text: $scale)
            if kind == "buy" || kind == "sell" {
                TextField("数量整数，例如 1.25 份填 125，小数位填 2", text: $units)
            }
            TextField(kind == "price" ? "每份报价（最小货币单位）" : "总额（最小货币单位）", text: $gross)
            if kind == "price" {
                TextField("报价来源", text: $source)
                Toggle("允许后续估值沿用此报价", isOn: $carry)
            } else { TextField("费用（最小货币单位）", text: $fee) }
            Button("预览投资记录", action: preview).frame(minHeight: 48)
            if !error.isEmpty { Text(error) }
        }
        Section("持仓与收益") {
            let through = validDate(day) ? day : "9999-12-30"
            Text(validDate(day) ? "截至 " + day : "全部记录，输入日期可查看当日估值")
            ForEach(journal.investedHoldings(through: through), id: \.key) { holding in
                if let value = try? holding.project(through: through) {
                    VStack(alignment: .leading) {
                        Text(journal.accountLabel(value.key.account) + " · " + value.key.instrument).bold()
                        Text("数量整数 " + String(value.units) + " · 小数位 " + String(holding.unitScale))
                        LabeledContent("剩余成本", value: model.money(value.cost))
                        LabeledContent("已实现", value: model.money(value.realized))
                        LabeledContent("股息", value: model.money(value.dividends))
                        LabeledContent("市值", value: model.money(value.market))
                        LabeledContent("未实现", value: model.money(value.unrealized))
                        Button("选择持仓") {
                            account = value.key.account
                            instrument = value.key.instrument
                            scale = String(holding.unitScale)
                        }.frame(minHeight: 48)
                    }
                }
            }
        }
    }
}
