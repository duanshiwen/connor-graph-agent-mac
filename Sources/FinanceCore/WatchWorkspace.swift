import SwiftUI

struct WatchDetail: View {
    let value: WatchSnapshot
    var body: some View {
        Text(value.market + " · " + value.instrument + " · " + value.currency.rawValue).font(.headline)
        Text(value.watch ? "已列入自选" : "未列入自选")
        if !value.note.isEmpty { Text(verbatim: value.note) }
        ForEach(value.quotes, id: \.date) { q in
            if let price = Int64(q.price_minor) {
                LabeledContent(q.date + " · " + q.source, value: value.currency.display(price))
            }
        }
    }
}

private struct VersionQuote: View {
    let value: WatchSnapshot
    @State private var date = ""
    @State private var priorFor: String?
    var body: some View {
        TextField("查价日期 YYYY-MM-DD", text: $date)
            .onChange(of: date) { _, _ in priorFor = nil }
        if validDate(date) {
            if let q = try? value.quote(through: date, confirmedPrior: priorFor == date),
               let price = Int64(q.price_minor) {
                LabeledContent(q.date + " · " + q.source, value: value.currency.rawValue + " " + value.currency.display(price))
            } else {
                Text("未找到可用报价。")
                if priorFor == nil && value.quotes.contains(where: { $0.date < date }) {
                    Button("确认查看此前最近报价") { priorFor = date }.frame(minHeight: 48)
                }
            }
        }
    }
}

struct WatchWorkspace: View {
    let model: FinanceViewModel
    let journal: Journal
    @State private var id = financeID()
    @State private var parent: String?
    @State private var instrument = ""
    @State private var market = ""
    @State private var currency = Currency.CNY
    @State private var watch = true
    @State private var note = ""
    @State private var quotes = [WatchSnapshot.Quote]()
    @State private var date = ""
    @State private var price = ""
    @State private var source = ""
    @State private var onlyWatched = true

    private var draft: WatchSnapshot {
        WatchSnapshot(id: id, instrument: instrument, market: market, currency: currency,
                      watch: watch, note: note, quotes: quotes)
    }

    private func load(_ value: WatchSnapshot?, head: String?) {
        id = value?.id ?? financeID()
        parent = head
        instrument = value?.instrument ?? ""
        market = value?.market ?? ""
        currency = value?.currency ?? journal.ledger.currency
        watch = value?.watch ?? true
        note = value?.note ?? ""
        quotes = value?.quotes ?? []
        date = ""
        price = ""
        source = ""
    }

    var body: some View {
        List {
            if model.hidden {
                Text("显示金额后可查看报价和投资笔记。")
            } else {
                Section(parent == nil ? "新标的" : "修改标的") {
                    Group {
                        TextField("市场代码", text: $market)
                        TextField("标的代码", text: $instrument)
                        Picker("报价币种", selection: $currency) {
                            ForEach(Currency.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                        }
                    }.disabled(parent != nil || !quotes.isEmpty)
                    Toggle("列入自选", isOn: $watch)
                    TextField("投资笔记", text: $note)
                    Button("重新填写新标的") { load(nil, head: nil) }.frame(minHeight: 48)
                }
                quoteEditor
                Section("保存前核对") {
                    WatchDetail(value: draft)
                    Button("预览保存") {
                        let snapshot = draft, head = parent
                        Task { await model.prepareWatch(snapshot, parent: head) }
                    }.disabled((try? draft.validate()) == nil || !price.isEmpty || !date.isEmpty || !source.isEmpty)
                        .frame(minHeight: 48)
                }
                history
            }
        }
    }

    private var quoteEditor: some View {
        Section("手动报价") {
            TextField("报价日期 YYYY-MM-DD", text: $date)
            TextField("单价 " + currency.rawValue, text: $price)
            TextField("报价来源", text: $source)
            Button(quotes.contains { $0.date == date } ? "更正当日报价" : "添加报价") {
                guard let n = try? currency.parse(price) else { return }
                let q = WatchSnapshot.Quote(date: date, price_minor: String(n), source: source)
                quotes = (quotes.filter { $0.date != date } + [q]).sorted { $0.date < $1.date }
                date = ""
                source = ""
                price = ""
            }.disabled(!validDate(date) || (try? currency.parse(price)) == nil ||
                       source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                       source.unicodeScalars.count > 80 || source.unicodeScalars.contains { $0.value < 32 || $0.value == 127 } ||
                       (quotes.count == 4096 && !quotes.contains { $0.date == date })).frame(minHeight: 48)
        }
    }

    private var history: some View {
        Section("历史记录") {
            Toggle("仅看当前自选", isOn: $onlyWatched)
            ForEach((journal.watchRequests ?? [:]).keys.sorted(), id: \.self) { key in
                if let current = journal.currentWatch(key), let value = current.command.observation?.snapshot,
                   !onlyWatched || value.watch {
                    DisclosureGroup(value.market + " · " + value.instrument) {
                        Button("修改最新版本") { load(value, head: current.id) }.frame(minHeight: 48)
                        ForEach(journal.watchHistory(key).reversed(), id: \.id) { op in
                            if let snapshot = op.command.observation?.snapshot {
                                DisclosureGroup("版本 " + String(op.sequence ?? 0)) {
                                    WatchDetail(value: snapshot)
                                    VersionQuote(value: snapshot)
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}
