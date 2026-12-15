import Foundation

struct TrendSnapshot: Sendable {
    struct Period: Sendable {
        let start: String
        let income, expense: Int64
        let sources: [Posting]
    }

    struct Category: Sendable {
        let name: String
        let kind: AccountKind
        let amount: Int64
        let basisPoints: Int?
        let sources: [Posting]
    }

    let daily, weekly: [Period]
    let categories: [Category]

    private struct Bucket {
        var income = Decimal.zero, expense = Decimal.zero
        var sources = [String: Posting]()

        var ordered: [Posting] { sources.values.sorted { $0.id.utf8.lexicographicallyPrecedes($1.id.utf8) } }

        mutating func add(_ amount: Decimal, kind: AccountKind, tx: Posting) {
            if kind == .income { income += amount } else { expense += amount }
            sources[tx.id] = tx
        }

        func period(_ date: String) throws -> Period {
            try Period(start: date, income: checked(income), expense: checked(expense), sources: ordered)
        }
    }

    private static func days(from: String, until: String) throws -> [(day: String, week: String)] {
        guard validDate(from), validDate(until), from < until, var year = Int(from.prefix(4)),
              var month = Int(from.dropFirst(5).prefix(2)), var day = Int(from.suffix(2))
        else { throw FinanceError.invalid }
        // 0001-01-01 is Monday in the proleptic Gregorian calendar.
        let prior = year - 1
        var ordinal = prior * 365 + prior / 4 - prior / 100 + prior / 400 + day - 1
        for m in 1..<month { ordinal += daysInMonth(year: year, month: m) }
        var date = from, week = from, result = [(String, String)]()
        while date < until {
            guard result.count < 366 else { throw FinanceError.invalid }
            if ordinal % 7 == 0 { week = date }
            result.append((date, week))
            ordinal += 1
            day += 1
            if day > daysInMonth(year: year, month: month) {
                day = 1
                month += 1
                if month == 13 { year += 1; month = 1 }
            }
            date = String(format: "%04d-%02d-%02d", year, month, day)
        }
        return result
    }

    private static func share(_ amount: Decimal, total: Decimal) -> Int? {
        guard amount > 0, total > 0 else { return nil }
        var low = 0, high = 10000
        while low < high {
            let middle = (low + high + 1) / 2
            if Decimal(middle) * total <= amount * 10000 { low = middle } else { high = middle - 1 }
        }
        return low
    }

    init(ledger: Ledger, from: String, until: String) throws {
        let dates = try Self.days(from: from, until: until)
        _ = try ledger.statement(from: from, until: until, liquid: [])
        let week = Dictionary(uniqueKeysWithValues: dates.map { ($0.day, $0.week) })
        var days = [String: Bucket](), weeks = [String: Bucket](), accounts = [String: Bucket]()
        var seen = Set<String>()
        for tx in ledger.transactions {
            guard let start = week[tx.business_date], seen.insert(tx.id).inserted else { continue }
            for entry in tx.entries {
                guard let kind = ledger.accounts[entry.account], kind == .income || kind == .expense else { continue }
                let amount = kind == .income ? -Decimal(entry.amount) : Decimal(entry.amount)
                days[tx.business_date, default: Bucket()].add(amount, kind: kind, tx: tx)
                weeks[start, default: Bucket()].add(amount, kind: kind, tx: tx)
                accounts[entry.account, default: Bucket()].add(amount, kind: kind, tx: tx)
            }
        }
        daily = try dates.map { try days[$0.day, default: Bucket()].period($0.day) }
        weekly = try dates.filter { $0.day == $0.week }.map { try weeks[$0.day, default: Bucket()].period($0.day) }
        var totals = [AccountKind: Decimal]()
        for (name, bucket) in accounts {
            guard let kind = ledger.accounts[name] else { throw FinanceError.invalid }
            totals[kind, default: 0] += max(0, bucket.income + bucket.expense)
        }
        categories = try accounts.keys.sorted().map { name in
            guard let bucket = accounts[name], let kind = ledger.accounts[name] else { throw FinanceError.invalid }
            let amount = bucket.income + bucket.expense
            return try Category(name: name, kind: kind, amount: checked(amount),
                                basisPoints: Self.share(amount, total: totals[kind, default: 0]), sources: bucket.ordered)
        }
    }
}
