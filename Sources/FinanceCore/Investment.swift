import Foundation

struct Investment: Codable, Equatable, Sendable {
    let key: HoldingKey
    let scale: Int
    let cash, income: String
    let trade: Trade?
    let quote: Holding.Price?
    let parent: String?
}

extension Journal {
    var investments: [Investment] {
        history.values.filter { $0.command.investment != nil }
            .sorted { ($0.sequence ?? 0) < ($1.sequence ?? 0) }.compactMap { $0.command.investment }
    }

    func investedHoldings(through day: String) -> [Holding] {
        let grouped = Dictionary(grouping: investments, by: \.key)
        return grouped.compactMap { (key, rows) -> Holding? in
            let trades = rows.compactMap(\.trade).filter { $0.date <= day }
            guard !trades.isEmpty, let first = rows.first else { return nil }
            let quote = rows.compactMap(\.quote).filter { $0.date <= day }.last
            return Holding(key: key, unitScale: first.scale, events: trades, price: quote)
        }.sorted { ($0.key.account, $0.key.instrument) < ($1.key.account, $1.key.instrument) }
    }

    func investmentMutation(_ item: Investment, request: String) throws -> Mutation {
        let key = item.key
        let prior = history.values.filter { $0.command.investment?.key == key }
            .max { ($0.sequence ?? 0) < ($1.sequence ?? 0) }
        guard key.currency == ledger.currency, ledger.accounts[key.account] == .asset,
              !liquid.contains(key.account), !unknown.contains(key.account),
              ledger.accounts[item.cash] == .asset, item.cash != key.account,
              !investments.contains(where: { $0.key.account == item.cash || $0.cash == key.account }),
              ledger.accounts[item.income] == .income,
              archived.isDisjoint(with: [key.account, item.cash, item.income]),
              !key.instrument.isEmpty, key.instrument.utf8.count <= 128,
              key.instrument == key.instrument.trimmingCharacters(in: .whitespacesAndNewlines),
              key.instrument.rangeOfCharacter(from: .controlCharacters) == nil,
              item.parent == prior?.id, (item.trade != nil) != (item.quote != nil),
              (0...18).contains(item.scale) else { throw FinanceError.invalid }
        let rows = investments.filter { $0.key == key }
        guard rows.allSatisfy({ $0.scale == item.scale }) else { throw FinanceError.stale }
        var changes = [Revision]()
        if let trade = item.trade {
            let trades = rows.compactMap(\.trade)
            guard trade.id == request, trade.date >= (trades.last?.date ?? "0001-01-01"),
                  heads[trade.id] == nil else { throw FinanceError.stale }
            func value(_ events: [Trade]) throws -> HoldingValue {
                try Holding(key: key, unitScale: item.scale, events: events, price: nil).project(through: trade.date)
            }
            let old = try value(trades), new = try value(trades + [trade])
            guard trade.kind != .dividend || old.units > 0 else { throw FinanceError.invalid }
            let gain = try checked(Decimal(new.realized) - Decimal(old.realized)
                                   + Decimal(new.dividends) - Decimal(old.dividends))
            let basis = new.cost - old.cost
            let cash = try checked(Decimal(gain) - Decimal(basis))
            var lines = [Entry]()
            if cash != 0 { lines.append(try Entry(item.cash, cash)) }
            if basis != 0 { lines.append(try Entry(key.account, basis)) }
            if gain != 0 { lines.append(try Entry(item.income, -gain)) }
            let posting = Posting(id: trade.id, business_date: trade.date, entries: lines)
            try posting.validate(ledger.accounts)
            changes.append(Revision(txID: trade.id, parent: nil, replacement: posting))
        } else if let quote = item.quote {
            guard quote.source.utf8.count <= 160, !quote.source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  quote.date >= (rows.compactMap(\.quote).last?.date ?? "0001-01-01"),
                  quote.date < "9999-12-31" else { throw FinanceError.invalid }
            let holding = Holding(key: key, unitScale: item.scale, events: rows.compactMap(\.trade), price: quote)
            guard try holding.project(through: quote.date).units > 0 else { throw FinanceError.invalid }
        }
        return Mutation(requestID: request, bookID: bookID, currency: ledger.currency, changes: changes, investment: item)
    }
}
