import Foundation
import SwiftUI

enum LocalMetric: String, CaseIterable, Sendable {
    case budget = "当月总预算还剩多少"
    case claims = "当前报销待收多少"
    case cost = "月末持仓成本是多少"
    case market = "月末持仓市值是多少"

    func answer(_ journal: Journal, month: String) throws -> Int64 {
        guard validDate(month+"-01"), let year = Int(month.prefix(4)), let number = Int(month.suffix(2)),
              year < 9999 else { throw FinanceError.invalid }
        switch self {
        case .budget:
            let candidates = try (journal.budgetRequests ?? [:]).keys.compactMap { try journal.currentBudget($0) }.filter {
                $0.budget.expense == nil && $0.budget.firstMonth <= month && $0.budget.lastMonth >= month
            }
            guard candidates.count == 1, let value = candidates.first,
                  let startYear = Int(value.budget.firstMonth.prefix(4)), let startMonth = Int(value.budget.firstMonth.suffix(2))
            else { throw FinanceError.invalid }
            let index = (year-startYear)*12+number-startMonth
            guard value.remaining.indices.contains(index) else { throw FinanceError.invalid }
            return value.remaining[index]
        case .claims:
            let review = try journal.currentClaims(available: [])
            guard journal.claimRevisionID != nil, review.staleTransactions.isEmpty else { throw FinanceError.stale }
            return try checked(review.balances.values.reduce(Decimal.zero) { $0 + Decimal($1.outstanding) })
        case .cost, .market:
            let day = month + "-" + String(daysInMonth(year: year, month: number))
            let until = String(format: "%04d-%02d-01", year + number/12, number%12+1)
            let totals = try journal.ledger.statement(from: "0001-01-01", until: until, liquid: journal.liquid)
            let holdings = journal.investedHoldings(through: day)
            guard !holdings.isEmpty else { throw FinanceError.invalid }
            var costs = [String:Decimal](), amount = Decimal.zero
            for holding in holdings {
                guard holding.key.currency == journal.ledger.currency else { throw FinanceError.unsupported }
                let item = try Holding(key: holding.key, unitScale: holding.unitScale, events: holding.events,
                                       price: self == .market ? holding.price : nil).project(through: day)
                costs[item.key.account, default: .zero] += Decimal(item.cost)
                if self == .cost { amount += Decimal(item.cost) }
                else if item.units != 0 {
                    guard holding.price?.date == day, let value = item.market else { throw FinanceError.invalid }
                    amount += Decimal(value)
                }
            }
            guard costs.allSatisfy({ Decimal(totals.balances[$0.key] ?? 0) == $0.value }) else { throw FinanceError.stale }
            return try checked(amount)
        }
    }
}

struct PrivateQuestionSection: View {
    let service: FinanceService
    let journal: Journal
    let month: String
    @State private var field = LocalMetric.budget
    @State private var text = ""
    @State private var serial = 0
    @State private var busy = false

    private func clear() { serial += 1; text = "" }
    var body: some View {
        Section("本机私密问答") {
            Picker("问题", selection: $field) {
                ForEach(LocalMetric.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            Button("仅授权本次本机汇总") {
                clear()
                let selection = field, period = month, token = serial
                busy = true
                Task {
                    defer { busy = false }
                    do {
                        let value = try await service.oneTimeLocalAnswer(selection, month: period, book: journal.bookID)
                        if serial == token { text = journal.ledger.currency.rawValue + " " + journal.ledger.currency.display(value) }
                    } catch { if serial == token { text = "请检查月份、权限、待核记录及月末报价。" } }
                }
            }.disabled(busy).frame(minHeight: 48)
            if !text.isEmpty { Text(text).privacySensitive() }
        }.onChange(of: month) { _,_ in clear() }.onChange(of: field) { _,_ in clear() }
            .onChange(of: journal.history.count) { _,_ in clear() }.onDisappear { clear() }
    }
}
