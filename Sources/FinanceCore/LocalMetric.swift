import Foundation
import SwiftUI

enum LocalMetric: String, CaseIterable, Sendable {
    case budget = "当月总预算还剩多少"
    case claims = "当前报销待收多少"
    case cost = "月末持仓成本是多少"
    case market = "月末持仓市值是多少"

    struct Answer: Sendable {
        let amount: Int64
        let basis: String
    }

    func answer(_ journal: Journal, month: String) throws -> Answer {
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
            let available: Int64
            if let plan = value.budget.plan {
                let rows = try plan.rows(in: journal.ledger)
                guard rows.indices.contains(index) else { throw FinanceError.invalid }
                available = rows[index].available
            } else {
                let carry = index > 0 && value.budget.carryPositive ? max(0,value.remaining[index-1]) : 0
                available = try checked(Decimal(value.budget.cap)+Decimal(carry))
            }
            let remaining = value.remaining[index]
            let spent = try checked(Decimal(available)-Decimal(remaining))
            return Answer(amount: remaining, basis: "可用预算 \(journal.ledger.currency.display(available)) − 净支出 \(journal.ledger.currency.display(spent))")
        case .claims:
            let review = try journal.currentClaims(available: [])
            guard journal.claimRevisionID != nil, review.staleTransactions.isEmpty else { throw FinanceError.stale }
            func sum(_ field: KeyPath<ClaimBalance,Int64>) throws -> Int64 {
                try checked(review.balances.values.reduce(Decimal.zero) { $0 + Decimal($1[keyPath: field]) })
            }
            let unit = journal.ledger.currency
            return try Answer(amount: sum(\.outstanding),
                basis: "垫付 \(unit.display(sum(\.advanced))) − 到账 \(unit.display(sum(\.received))) − 转自费 \(unit.display(sum(\.personal)))")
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
            return try Answer(amount: checked(amount), basis: self == .cost ?
                "截至 \(day)，按移动平均成本汇总并核对持仓账户" : "截至 \(day)，按持有数量及当日单价汇总")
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
                        let approval = try await service.authorizeLocalQuestionFromNativeView(selection, month: period,
                            book: journal.bookID, revision: journal.history.count)
                        guard serial == token else { return }
                        let answer = try await service.oneTimeLocalAnswer(approval)
                        if serial == token {
                            text = journal.ledger.currency.rawValue + " " + journal.ledger.currency.display(answer.amount) + "\n" + answer.basis
                        }
                    } catch { if serial == token { text = "请检查月份、权限、待核记录及月末报价。" } }
                }
            }.disabled(busy).frame(minHeight: 48)
            if !text.isEmpty { Text(text).privacySensitive() }
        }.onChange(of: month) { _,_ in clear() }.onChange(of: field) { _,_ in clear() }
            .onChange(of: journal.history.count) { _,_ in clear() }.onDisappear { clear() }
    }
}
