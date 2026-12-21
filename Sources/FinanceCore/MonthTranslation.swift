import Foundation

extension Journal {
    func lineTranslation(inputs: MonthReport.Inputs, rates: [ExchangeQuote], start: String, through: String,
                         statement: Statement, portfolio: Portfolio, gaps: inout [String]) throws -> MonthReport.Translation {
        let quotes = rates + [inputs.closingRate].compactMap { $0 }
        guard quotes.count <= 4096, Set(quotes.map(\.date)).count == quotes.count else { throw FinanceError.invalid }
        for item in quotes {
            guard item.from == ledger.currency, item.to == inputs.display, item.from != item.to,
                  item.date <= through, !item.source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  item.source.utf8.count <= 160, item.source.rangeOfCharacter(from: .controlCharacters) == nil
            else { throw FinanceError.invalid }
            _ = try item.convert(0, through: item.date)
        }
        let sorted = quotes.sorted { $0.date > $1.date }
        var missing = Set<String>()
        func add(_ amount: Int64, _ date: String, to total: inout Decimal?) throws {
            if amount == 0 { return }
            var converted = amount
            if ledger.currency != inputs.display {
                guard let quote = sorted.first(where: { $0.date <= date }),
                      let value = try quote.convert(amount, through: date) else {
                    missing.insert(date == through ? "缺少期末汇率" : "缺少汇率 · " + date)
                    total = nil
                    return
                }
                converted = value
            }
            total = total.map { $0 + Decimal(converted) }
        }
        func narrow(_ amount: Decimal?) throws -> Int64? { try amount.map { try checked($0) } }
        func position(_ base: Statement, _ values: Portfolio, _ date: String) throws -> Int64? {
            var sum: Decimal? = values.valuedNet == nil ? nil : .zero
            for (id,balance) in base.balances where ledger.accounts[id] == .asset || ledger.accounts[id] == .liability {
                var residual = Decimal(balance)
                for holding in values.values where holding.key.account == id {
                    residual -= Decimal(holding.cost)
                    if let market = holding.market { try add(market, date, to: &sum) }
                    else { missing.insert("缺少报价 · " + date + " · " + holding.key.instrument); sum = nil }
                }
                try add(checked(residual), date, to: &sum)
            }
            return try narrow(sum)
        }
        let closing = try position(statement,portfolio,through)
        var opening: Int64? = 0
        var previous = [HoldingKey:HoldingValue]()
        if start > "0001-01-01" {
            guard let y = Int(start.prefix(4)), let m = Int(start.dropFirst(5).prefix(2)) else { throw FinanceError.invalid }
            let day = try FinanceAnalysis.dueDate(year: m == 1 ? y-1 : y, month: m == 1 ? 12 : m-1, anchor: 31)
            let base = try ledger.statement(from: "0001-01-01", until: start, liquid: liquid, unknown: unknown)
            let historical = investedHoldings(through: day)
            let holdings = historical.isEmpty ? inputs.holdings.map { item in
                Holding(key: item.key, unitScale: item.unitScale, events: item.events,
                        price: item.price.flatMap { $0.date <= day ? $0 : nil })
            } : historical
            let prior = try Portfolio(holdings: holdings, through: day, currency: ledger.currency, bookNet: base.netAssets)
            opening = try position(base,prior,day)
            previous = Dictionary(uniqueKeysWithValues: prior.values.map { ($0.key,$0) })
        }
        var income: Decimal? = 0, expense: Decimal? = 0, book: Decimal? = 0, valuation: Decimal? = 0
        for row in ledger.transactions where row.business_date >= start && row.business_date <= through {
            for line in row.entries {
                switch ledger.accounts[line.account] {
                case .income: try add(checked(-Decimal(line.amount)), row.business_date, to: &income)
                case .expense: try add(line.amount, row.business_date, to: &expense)
                case .asset, .liability: try add(line.amount, row.business_date, to: &book)
                default: break
                }
            }
        }
        for item in portfolio.values {
            guard let delta = item.unrealized else { valuation = nil; continue }
            let prior = previous[item.key]
            if prior != nil && prior?.unrealized == nil { valuation = nil; continue }
            try add(checked(Decimal(delta)-Decimal(prior?.unrealized ?? 0)), through, to: &valuation)
        }
        var difference: Int64?
        if let opening, let closing, let book, let valuation {
            difference = try checked(Decimal(closing)-Decimal(opening)-book-valuation)
        }
        gaps += missing.sorted()
        return try .init(income: narrow(income), expense: narrow(expense), opening: opening, closing: closing,
                         bookChange: narrow(book), valuation: narrow(valuation), difference: difference)
    }
}
