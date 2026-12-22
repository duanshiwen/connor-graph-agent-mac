import Foundation

enum FinanceError: Error, Equatable {
    case invalid, overflow, unbalanced, duplicate, stale, locked, denied, unsupported, corrupt
}

enum Currency: String, Codable, Sendable, CaseIterable {
    case CNY, USD, HKD, EUR, JPY
    var scale: Int { self == .JPY ? 0 : 2 }

    func parse(_ amount: String) throws -> Int64 {
        let parts = amount.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...2).contains(parts.count),
              parts.allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } }),
              parts[0] == "0" || parts[0].first != "0" else { throw FinanceError.invalid }
        let fraction = parts.count == 2 ? String(parts[1]) : ""
        guard fraction.count <= scale else { throw FinanceError.invalid }
        let digits = String(parts[0]) + fraction + String(repeating: "0", count: scale - fraction.count)
        guard let result = Int64(digits), result > 0 else { throw FinanceError.invalid }
        return result
    }

    func display(_ minor: Int64) -> String {
        guard scale != 0 else { return String(minor) }
        let value = minor.magnitude
        return "\(minor < 0 ? "-" : "")\(value / 100).\(value % 100 < 10 ? "0" : "")\(value % 100)"
    }
}

func checked(_ value: Decimal) throws -> Int64 {
    guard !value.isNaN, value >= -Decimal(Int64.max), value <= Decimal(Int64.max) else {
        throw FinanceError.overflow
    }
    let minor = NSDecimalNumber(decimal: value).int64Value
    guard Decimal(minor) == value else { throw FinanceError.invalid }
    return minor
}

func validDate(_ value: String) -> Bool {
    let p = value.split(separator: "-")
    guard p.count == 3, let y = Int(p[0]), let m = Int(p[1]), let d = Int(p[2]),
          (1...9999).contains(y), (1...12).contains(m),
          value == String(format: "%04d-%02d-%02d", y, m, d) else { return false }
    return (1...daysInMonth(year: y, month: m)).contains(d)
}

func daysInMonth(year y: Int, month m: Int) -> Int {
    let leap = y % 4 == 0 && (y % 100 != 0 || y % 400 == 0)
    return [31, leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31][m - 1]
}

enum AccountKind: String, Codable, Sendable { case asset, liability, income, expense, equity }

struct Entry: Codable, Equatable, Sendable {
    let account: String
    let amount: Int64

    init(_ account: String, _ amount: Int64) throws {
        guard !account.isEmpty, amount != 0, amount != Int64.min else { throw FinanceError.invalid }
        self.account = account
        self.amount = amount
    }

    init(from decoder: Decoder) throws {
        var pair = try decoder.unkeyedContainer()
        let account = try pair.decode(String.self)
        let raw = try pair.decode(String.self)
        guard pair.isAtEnd, let n = Int64(raw), String(n) == raw else { throw FinanceError.invalid }
        try self.init(account, n)
    }

    func encode(to encoder: Encoder) throws {
        var pair = encoder.unkeyedContainer()
        try pair.encode(account)
        try pair.encode(String(amount))
    }
}

struct Posting: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let business_date: String
    let entries: [Entry]
    var original_tx_id: String?
    var strong_key: String?
    var note: String?
    var privateMerchant: String?
    var initialLabelIDs: [String]?
    var paymentChannel: String?
    var refundHold: RefundHold?

    func validate(_ accounts: [String: AccountKind]) throws {
        guard !id.isEmpty, validDate(business_date), entries.count >= 2,
              entries.allSatisfy({ accounts[$0.account] != nil }) else { throw FinanceError.invalid }
        if original_tx_id == nil && entries.contains(where: {
            accounts[$0.account] == .expense && $0.amount < 0
        }) { throw FinanceError.invalid }
        for merchant in [privateMerchant,paymentChannel].compactMap({ $0 }) {
            guard (1...80).contains(merchant.unicodeScalars.count),
                  merchant.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }),
                  !merchant.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty else { throw FinanceError.invalid }
        }
        if let key = strong_key, key.isEmpty { throw FinanceError.invalid }
        let debit = entries.filter { $0.amount > 0 }.reduce(Decimal.zero) { $0 + Decimal($1.amount) }
        _ = try checked(debit)
        guard entries.reduce(Decimal.zero, { $0 + Decimal($1.amount) }) == 0 else {
            throw FinanceError.unbalanced
        }
    }
}

struct Statement: Codable, Sendable, Equatable {
    let balances: [String: Int64]
    let categories: [String: Int64]
    let income, expense, debt, surplus, knownAssets, cashFlow: Int64
    let missingOpenings: Set<String>
    var netAssets: Int64? { missingOpenings.isEmpty ? knownAssets : nil }
}

struct Ledger: Codable, Equatable, Sendable {
    let currency: Currency
    let timezone: String
    let accounts: [String: AccountKind]
    var transactions: [Posting]

    func statement(from: String, until: String, liquid: Set<String>, unknown: Set<String> = []) throws -> Statement {
        guard validDate(from), validDate(until), from < until,
              TimeZone(identifier: timezone) != nil,
              liquid.allSatisfy({ accounts[$0] == .asset }),
              unknown.allSatisfy({ accounts[$0] == .asset || accounts[$0] == .liability }) else {
            throw FinanceError.invalid
        }
        var sums = accounts.mapValues { _ in Decimal.zero }
        var income = Decimal.zero, expense = Decimal.zero, cash = Decimal.zero
        var categories = [String: Decimal]()
        var seen = [String: Posting]()
        var sources = Set<String>()
        var refunds = [String: [String: Decimal]]()
        for t in transactions {
            if let previous = seen[t.id] {
                guard t == previous else { throw FinanceError.duplicate }
                continue
            }
            try t.validate(accounts)
            seen[t.id] = t
            if let key = t.strong_key, !sources.insert(key).inserted { throw FinanceError.duplicate }
            if let original = t.original_tx_id {
                guard t.entries.contains(where: { accounts[$0.account] == .expense }) else {
                    throw FinanceError.invalid
                }
                for line in t.entries {
                    if accounts[line.account] == .expense && line.amount < 0 {
                        refunds[original, default: [:]][line.account, default: 0] -= Decimal(line.amount)
                    } else if line.amount < 0 || !(accounts[line.account] == .asset || accounts[line.account] == .liability) {
                        throw FinanceError.invalid
                    }
                }
            }
            if t.business_date >= until { continue }
            let isEquityMovement = t.entries.contains { accounts[$0.account] == .equity }
            for line in t.entries {
                let amount = Decimal(line.amount)
                sums[line.account, default: 0] += amount
                if t.business_date < from { continue }
                if !isEquityMovement && liquid.contains(line.account) { cash += amount }
                switch accounts[line.account] {
                case .income: income -= amount
                case .expense:
                    expense += amount
                    categories[line.account, default: 0] += amount
                default: break
                }
            }
        }
        for (id, amounts) in refunds {
            guard let original = seen[id], original.original_tx_id == nil else { throw FinanceError.invalid }
            for (category, amount) in amounts {
                let limit = original.entries.filter { $0.account == category }.reduce(Decimal.zero) { $0 + Decimal($1.amount) }
                guard amount <= limit else { throw FinanceError.invalid }
            }
        }
        var net = Decimal.zero, debt = Decimal.zero
        for (id, amount) in sums where !unknown.contains(id) {
            if accounts[id] == .asset { net += amount }
            if accounts[id] == .liability { net += amount; debt -= amount }
        }
        let balances = try sums.filter { !unknown.contains($0.key) }.mapValues(checked)
        return try Statement(balances: balances, categories: categories.mapValues(checked),
                             income: checked(income), expense: checked(expense), debt: checked(debt),
                             surplus: checked(income - expense), knownAssets: checked(net),
                             cashFlow: checked(cash), missingOpenings: unknown)
    }
}
