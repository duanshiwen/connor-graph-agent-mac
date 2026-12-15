import SwiftUI

struct BalanceComparison: Sendable {
    let book, reported, difference: Int64
    let items: [Posting]

    init(_ journal: Journal, account: String, through: String, balance: String) throws {
        let ledger = journal.ledger
        let kind = ledger.accounts[account]
        guard kind == .asset || kind == .liability, validDate(through),
              !journal.unknown.contains(account),
              through >= (journal.openingDates[account] ?? "0001-01-01")
        else { throw FinanceError.invalid }
        let negative = balance.hasPrefix("-")
        let digits = negative ? String(balance.dropFirst()) : balance
        if ["0", "0.0", "0.00"].prefix(ledger.currency.scale + 1).contains(digits), !negative {
            reported = 0
        } else {
            reported = try ledger.currency.parse(digits) * (negative ? -1 : 1)
        }
        items = ledger.transactions.filter {
            $0.business_date <= through && $0.entries.contains { $0.account == account }
        }.sorted { ($0.business_date, $0.id) > ($1.business_date, $1.id) }
        var total = Decimal.zero
        for tx in items {
            for line in tx.entries where line.account == account { total += Decimal(line.amount) }
        }
        book = try checked(kind == .liability ? -total : total)
        difference = try checked(Decimal(reported) - Decimal(book))
    }
}

struct AccountComparisonView: View {
    let journal: Journal
    let account: String
    let hidden: Bool
    @State private var through = ""
    @State private var balance = ""
    @State private var comparison: BalanceComparison?
    @State private var failed = false

    private func money(_ value: Int64) -> String {
        journal.ledger.currency.rawValue + " " + journal.ledger.currency.display(value)
    }

    var body: some View {
        Form {
            if hidden {
                Text("显示金额后可核对余额。")
            } else if journal.unknown.contains(account) {
                Text("期初余额未知，暂时无法核对。")
            } else {
                Section("核对截止日结束时的余额") {
                    TextField("截止日 YYYY-MM-DD", text: $through)
                    TextField(journal.ledger.accounts[account] == .liability ?
                              "账单欠款，溢缴填负数" : "账单余额", text: $balance)
                    Button("计算差额") {
                        comparison = try? BalanceComparison(journal, account: account, through: through, balance: balance)
                        failed = comparison == nil
                    }.frame(minHeight: 48)
                    if failed { Text("请核对日期、期初范围和金额。") }
                    if let comparison {
                        LabeledContent("账面余额", value: money(comparison.book))
                        LabeledContent("账单减账面", value: money(comparison.difference))
                        Text("仅供比对，未修改余额或保存核对状态。")
                    }
                }
                if let comparison {
                    Section("截至当日的流水") {
                        ForEach(comparison.items) { tx in
                            Text(tx.business_date + " " + (tx.note ?? ""))
                            ForEach(tx.entries.indices, id: \.self) { i in
                                LabeledContent(tx.entries[i].account, value: money(tx.entries[i].amount))
                            }
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle(account)
        .onChange(of: through) { comparison = nil; failed = false }
        .onChange(of: balance) { comparison = nil; failed = false }
        .onChange(of: journal.heads) { comparison = nil }
    }
}
