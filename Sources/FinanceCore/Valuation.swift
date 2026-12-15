import Foundation

struct HoldingKey: Codable, Hashable, Sendable {
    let account, instrument: String
    let currency: Currency
}

struct Trade: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable { case buy, sell, dividend }
    let id, date: String
    let kind: Kind
    let units, gross, fee: String
}

struct Holding: Codable, Equatable, Sendable {
    struct Price: Codable, Equatable, Sendable {
        let date, source: String
        let minor: Int64
        var confirmedPrior = false
    }
    let key: HoldingKey
    let unitScale: Int
    let events: [Trade]
    let price: Price?

    func project(through: String) throws -> HoldingValue {
        guard validDate(through), !key.account.isEmpty, !key.instrument.isEmpty,
              (0...18).contains(unitScale) else { throw FinanceError.invalid }
        func amount(_ text: String) throws -> Int64 {
            guard let value = Int64(text), value >= 0, String(value) == text else { throw FinanceError.invalid }
            return value
        }
        var position = Position(), dividends = Decimal.zero, seen = [String: Trade]()
        for event in events {
            guard validDate(event.date), !event.id.isEmpty else { throw FinanceError.invalid }
            if let prior = seen[event.id] {
                guard prior == event else { throw FinanceError.duplicate }
                continue
            }
            seen[event.id] = event
            guard event.date <= through else { continue }
            let units = try amount(event.units), gross = try amount(event.gross), fee = try amount(event.fee)
            switch event.kind {
            case .buy: try position.buy(quantity: units, gross: gross, fee: fee)
            case .sell: try position.sell(quantity: units, gross: gross, fee: fee)
            case .dividend:
                guard units == 0, gross > 0, fee <= gross else { throw FinanceError.invalid }
                dividends += Decimal(gross) - Decimal(fee)
            }
        }
        var market: Int64? = position.units == 0 ? 0 : nil
        if let price {
            guard validDate(price.date), !price.source.isEmpty, price.date <= through,
                  price.minor > 0 else { throw FinanceError.invalid }
            if price.date == through || price.confirmedPrior {
                let denominator = (0..<unitScale).reduce(Int64(1)) { value, _ in value * 10 }
                market = try FinanceAnalysis.scale(position.units, by: price.minor, over: denominator)
            }
        }
        return try HoldingValue(key: key, units: position.units, cost: position.cost,
                                realized: position.realized, dividends: checked(dividends), market: market)
    }
}

struct HoldingValue: Codable, Equatable, Sendable {
    let key: HoldingKey
    let units, cost, realized, dividends: Int64
    let market: Int64?
    var unrealized: Int64? { market.map { $0 - cost } }
}

struct ExchangeQuote: Codable, Equatable, Sendable {
    let from, to: Currency
    let date, rate, source: String
    var confirmedPrior = false

    func convert(_ minor: Int64, through: String) throws -> Int64? {
        guard validDate(through), validDate(date), date <= through, !source.isEmpty else { throw FinanceError.invalid }
        guard date == through || confirmedPrior else { return nil }
        return try FinanceAnalysis.convert(minor, from: from, to: to, rate: rate)
    }
}

struct Portfolio: Codable, Equatable, Sendable {
    let values: [HoldingValue]
    let valuedNet: Int64?
    var missingPrices: [HoldingKey] { values.filter { $0.market == nil }.map(\.key) }

    init(holdings: [Holding], through: String, currency: Currency, bookNet: Int64?) throws {
        var seen = Set<HoldingKey>(), trades = [String: HoldingKey]()
        var delta = Decimal.zero, rows = [HoldingValue]()
        for holding in holdings {
            guard holding.key.currency == currency, seen.insert(holding.key).inserted else { throw FinanceError.invalid }
            for trade in holding.events {
                if let existing = trades[trade.id], existing != holding.key { throw FinanceError.duplicate }
                trades[trade.id] = holding.key
            }
            let value = try holding.project(through: through)
            if let unrealized = value.unrealized { delta += Decimal(unrealized) }
            rows.append(value)
        }
        values = rows
        // The cash proceeds, realized gain and dividends are already reflected
        // in the book. Replace only the open cost basis with market value.
        if let bookNet, rows.allSatisfy({ $0.market != nil }) {
            valuedNet = try checked(Decimal(bookNet) + delta)
        } else { valuedNet = nil }
    }
}
