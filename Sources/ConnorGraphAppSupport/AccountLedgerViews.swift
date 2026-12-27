import SwiftUI

private func ledgerText(_ record: [String: ConnorJSONValue]?, _ key: String) -> String { record.map { AccountLedgerContract.text($0, key) } ?? "" }
private func ledgerMoney(_ value: String, _ currency: String) -> String {
    guard let n = Decimal(string: value) else { return "0" }
    if currency == "JPY" { return NSDecimalNumber(decimal: n).stringValue }
    let absolute = NSDecimalNumber(decimal: abs(n)).stringValue
    let padded = String(repeating: "0", count: max(0, 3 - absolute.count)) + absolute
    let split = padded.index(padded.endIndex, offsetBy: -2)
    return (n < 0 ? "−" : "") + String(padded[..<split]) + "." + String(padded[split...])
}
private func ledgerToday() -> String { let formatter = DateFormatter(); formatter.calendar = Calendar(identifier: .gregorian); formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.dateFormat = "yyyy-MM-dd"; return formatter.string(from: Date()) }
#if os(macOS)
private let ledgerOperationHeight: CGFloat = 40
#else
private let ledgerOperationHeight: CGFloat = 48
#endif
@MainActor public struct AccountLedgerListView: View {
    @Bindable private var model: AccountLedgerFeatureModel
    private let onBack: () -> Void
    public init(model: AccountLedgerFeatureModel, onBack: @escaping () -> Void) { self.model = model; self.onBack = onBack }
    public var body: some View {
        ScrollView { VStack(alignment: .leading, spacing: 12) {
            Button("← 返回工作入口", action: onBack).frame(minHeight: 48)
            Text("财务").font(.title2)
            Picker("当前账本", selection: $model.selectedBookID) {
                Text("选择账本").tag(String?.none)
                ForEach(model.books, id: \.ledgerID) { book in Text(ledgerText(book, "name")).tag(Optional(ledgerText(book, "id"))) }
            }.onChange(of: model.selectedBookID) { _, _ in model.reload() }
            Button("新建账本") { model.form = "book"; model.detailActive = true }.frame(minHeight: ledgerOperationHeight)
            ForEach(["总览", "流水", "账户"], id: \.self) { title in Button { model.open(title) } label: { Text(title).frame(maxWidth: .infinity, minHeight: 48, alignment: .leading) } }
            if model.books.isEmpty { Text("给这本账起个名字，就能开始记账。也可以在普通会话里直接告诉我。").foregroundStyle(.secondary) }
            if let error = model.errorMessage { Text(error).foregroundStyle(.red) }
        }.padding(16) }
    }
}
private extension Dictionary where Key == String, Value == ConnorJSONValue { var ledgerID: String { AccountLedgerContract.text(self, "id") } }
@MainActor public struct AccountLedgerDetailView: View {
    @Bindable private var model: AccountLedgerFeatureModel
    @State private var hidden = false
    @State private var pendingVoid: [String: ConnorJSONValue]?
    public init(model: AccountLedgerFeatureModel) { self.model = model }
    public var body: some View {
        ScrollView { VStack(alignment: .leading, spacing: 16) {
            if model.form == "book" || model.selectedBookID == nil { AccountLedgerFormView(model: model, kind: "book").id("book|" + model.runtime.scope) }
            else if !model.form.isEmpty { AccountLedgerFormView(model: model, kind: model.form).id(model.form + "|" + model.runtime.scope) }
            else {
                Text(ledgerText(model.selectedBook, "name") + " · " + model.section).font(.title2)
                if let error = model.errorMessage { Text(error).foregroundStyle(.red) }
                switch model.section {
                case "流水": transactionContent
                case "账户": accountContent
                default: overview
                }
            }
        }.padding(24).frame(maxWidth: 960, alignment: .leading).frame(maxWidth: .infinity, alignment: .topLeading) }
        .confirmationDialog("撤销这笔流水？", isPresented: Binding(get: { pendingVoid != nil }, set: { if !$0 { pendingVoid = nil } })) {
            if let tx = pendingVoid {
                Button("撤销流水", role: .destructive) { let id = ledgerText(tx, "id"); let revision = ledgerText(tx, "revisionId"); let request = UUID().uuidString; Task { if await model.perform({ try $0.void(id: id, expectedRevision: revision, requestID: request) }) { model.selectedTransactionID = nil }; pendingVoid = nil } }
            }
            Button("保留", role: .cancel) { pendingVoid = nil }
        } message: { Text("撤销后不再计入汇总，变更历史仍然保留。") }
    }
    private var overview: some View {
        VStack(alignment: .leading, spacing: 12) {
            Toggle("隐藏金额", isOn: $hidden)
            ForEach([("账面净资产", "netAssetsMinor"), ("本月收入", "incomeMinor"), ("本月净消费", "expenseMinor"), ("本月结余", "surplusMinor")], id: \.1) { label, key in Text(label + "  " + (hidden ? "••••" : ledgerMoney(ledgerText(model.summary, key), model.currency) + " " + model.currency)).font(.title3) }
            if case let .number(unknown)? = model.summary["unknownOpeningAccounts"], unknown > 0 { Text("部分账户期初未知，资产合计仅为已知小计。").foregroundStyle(.secondary) }
            Button("记一笔") { model.form = "record" }.frame(minHeight: ledgerOperationHeight)
            Button("查看流水") { model.open("流水") }.frame(minHeight: ledgerOperationHeight)
            Text("仅含已录入记录；这里显示账面余额。").foregroundStyle(.secondary)
        }
    }
    @ViewBuilder private var transactionContent: some View {
        if let tx = model.transactions.first(where: { ledgerText($0, "id") == model.selectedTransactionID }) {
            Button("← 返回流水") { model.selectedTransactionID = nil }.frame(minHeight: ledgerOperationHeight)
            Text(ledgerText(tx, "businessDate") + " · " + ledgerText(tx, "note"))
            if case let .array(entries)? = tx["entries"] {
                ForEach(Array(entries.enumerated()), id: \.offset) { _, value in if case let .object(entry) = value { Text(ledgerText(model.accounts.first { ledgerText($0, "id") == ledgerText(entry, "accountId") }, "name") + "  " + ledgerMoney(ledgerText(entry, "amountMinor"), model.currency)) } }
            }
            Text("来源记录：" + ledgerText(tx, "id")).textSelection(.enabled)
            Button("撤销流水", role: .destructive) { pendingVoid = tx }.frame(minHeight: ledgerOperationHeight)
        } else {
            Button("记一笔") { model.form = "record" }.frame(minHeight: ledgerOperationHeight)
            TextField("搜索备注或日期", text: $model.query).textFieldStyle(.roundedBorder)
            let values = model.transactions.filter { $0["voided"] != .bool(true) && (model.query.isEmpty || (ledgerText($0, "note") + ledgerText($0, "businessDate")).localizedCaseInsensitiveContains(model.query)) }.sorted { ledgerText($0, "businessDate") > ledgerText($1, "businessDate") }
            ForEach(Array(values.prefix(200)), id: \.ledgerID) { tx in Button { model.selectedTransactionID = ledgerText(tx, "id") } label: { Text(ledgerText(tx, "businessDate") + " · " + ledgerText(tx, "note") + " · " + ledgerText(tx, "kind")).frame(minHeight: ledgerOperationHeight, alignment: .leading) } }
            if values.isEmpty { Text("还没有符合条件的流水。").foregroundStyle(.secondary) }
        }
    }
    private var accountContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            Button("新增账户") { model.form = "account" }.frame(minHeight: ledgerOperationHeight)
            ForEach(model.accounts.filter { ["asset", "liability"].contains(ledgerText($0, "accountType")) }, id: \.ledgerID) { account in Text(ledgerText(account, "name") + " · " + ledgerText(account, "accountType") + (account["openingKnown"] == .bool(true) ? "" : " · 期初未知")) }
        }
    }
}
@MainActor private struct AccountLedgerFormView: View {
    @Bindable var model: AccountLedgerFeatureModel
    let kind: String
    @State private var name = "个人账本"
    @State private var currency = "CNY"
    @State private var zone = "Asia/Shanghai"
    @State private var accountType = "asset"
    @State private var transactionKind = "expense"
    @State private var amount = ""
    @State private var date = ledgerToday()
    @State private var note = ""
    @State private var from = ""
    @State private var to = ""
    @State private var original = ""
    @State private var request = UUID().uuidString
    init(model: AccountLedgerFeatureModel, kind: String) { self.model = model; self.kind = kind; _name = State(initialValue: kind == "book" ? "个人账本" : "") }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(kind == "book" ? "给这本账起个名字" : kind == "account" ? "新增资金账户" : "记一笔").font(.title2)
            if model.selectedBookID != nil { Button("← 返回") { model.form = "" }.frame(minHeight: ledgerOperationHeight) }
            if kind == "book" || kind == "account" { TextField("名称", text: $name) }
            if kind == "book" {
                Picker("记账币种", selection: $currency) { ForEach(["CNY", "USD", "HKD", "EUR", "JPY"], id: \.self) { Text($0) } }; TextField("账本时区", text: $zone)
            } else if kind == "account" {
                Picker("类型", selection: $accountType) { Text("资产").tag("asset"); Text("负债").tag("liability") }; TextField("期初余额（留空表示未知）", text: $amount); TextField("开通日期 yyyy-MM-dd", text: $date)
            } else {
                Picker("类型", selection: $transactionKind) { Text("支出").tag("expense"); Text("收入").tag("income"); Text("转账").tag("transfer"); Text("还款").tag("repayment"); Text("退款").tag("refund") }
                TextField("金额（" + model.currency + "）", text: $amount); TextField("日期 yyyy-MM-dd", text: $date); TextField("备注", text: $note)
                Picker("资金来源 / 贷方", selection: $from) { Text("请选择").tag(""); ForEach(model.accounts, id: \.ledgerID) { Text(ledgerText($0, "name")).tag(ledgerText($0, "id")) } }
                Picker("资金去向 / 借方", selection: $to) { Text("请选择").tag(""); ForEach(model.accounts, id: \.ledgerID) { Text(ledgerText($0, "name")).tag(ledgerText($0, "id")) } }
                if transactionKind == "refund" { TextField("原消费记录ID", text: $original) }
            }
            if let error = model.errorMessage { Text(error).foregroundStyle(.red) }
            Button(model.saving ? "保存中…" : "保存") { save() }.disabled(model.saving).frame(minHeight: ledgerOperationHeight)
        }.textFieldStyle(.roundedBorder)
    }
    private func save() {
        let name = name; let currency = currency; let zone = zone; let request = request; let type = accountType; let date = date; let amount = amount; let bookID = model.selectedBookID ?? ""; let bookCurrency = model.currency; let transactionKind = transactionKind; let from = from; let to = to; let note = note; let original = original; let kind = kind
        Task {
            if kind == "book" {
                if await model.createBook(name: name, currency: currency, zone: zone, request: request) { model.form = ""; model.section = "总览" }; return
            }
            let success = await model.perform { service in
                if kind == "account" { let opening: String?; if amount.isEmpty { opening = nil } else if amount == "0" { opening = "0" } else { opening = try AccountLedgerContract.parseAmount(amount, currency: bookCurrency) }; try service.createAccount(bookID: bookID, name: name, type: type, openingMinor: opening, date: date, requestID: request) }
                else { try service.record(bookID: bookID, kind: transactionKind, amount: amount, from: from, to: to, date: date, note: note, requestID: request, originalID: original.isEmpty ? nil : original) }
            }
            if success { model.form = ""; model.section = kind == "account" ? "账户" : kind == "book" ? "总览" : "流水" }
        }
    }
}
