import Foundation

enum FinanceAnalysis {
    // Preserve the full 128-bit product until division, then round ties to even.
    static func scale(_ amount: Int64, by multiplier: Int64, over divisor: Int64) throws -> Int64 {
        guard amount != .min, multiplier > 0, divisor > 0 else { throw FinanceError.invalid }
        let product = amount.magnitude.multipliedFullWidth(by: UInt64(multiplier))
        let d = UInt64(divisor)
        guard product.high < d else { throw FinanceError.overflow }
        let (q, r) = d.dividingFullWidth(product)
        let roundUp = r > d - r || (r == d - r && q % 2 != 0)
        guard q <= UInt64(Int64.max) - (roundUp ? 1 : 0) else { throw FinanceError.overflow }
        return (amount < 0 ? -1 : 1) * (Int64(q) + (roundUp ? 1 : 0))
    }

    static func convert(_ minor: Int64, from: Currency, to: Currency, rate: String?) throws -> Int64? {
        guard let rate else { return nil }
        guard minor != .min, rate.utf8.count <= 50 else { throw FinanceError.invalid }
        let parts = rate.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...2).contains(parts.count),
              parts.allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } }),
              parts[0] == "0" || parts[0].first != "0",
              rate.utf8.contains(where: { (49...57).contains($0) }) else { throw FinanceError.invalid }

        // Base-ten convolution keeps up to 50 rate digits intact even when the full product
        // exceeds UInt128. Each column accumulates at most 19 single-digit products.
        let multiplier = parts.joined().utf8.reversed().map { Int($0 - 48) }
        let units = String(minor.magnitude).utf8.reversed().map { Int($0 - 48) }
        let scale = from.scale + (parts.count == 2 ? parts[1].count : 0)
        let width = max(scale, multiplier.count + units.count + to.scale)
        var product = [Int](repeating: 0, count: width)
        for (i, a) in multiplier.enumerated() {
            for (j, b) in units.enumerated() {
                product[i + j + to.scale] += a * b
            }
        }
        for i in 0..<(width - 1) {
            product[i + 1] += product[i] / 10
            product[i] %= 10
        }
        var rounded: Int64 = 0
        for digit in product.dropFirst(scale).reversed() {
            guard rounded <= (Int64.max - Int64(digit)) / 10 else { throw FinanceError.overflow }
            rounded = rounded * 10 + Int64(digit)
        }
        if scale > 0 {
            let first = product[scale - 1]
            let tail = product.prefix(scale - 1).contains { $0 != 0 }
            if first > 5 || (first == 5 && (tail || rounded % 2 == 1)) {
                guard rounded < .max else { throw FinanceError.overflow }
                rounded += 1
            }
        }
        return minor < 0 ? -rounded : rounded
    }

    static func remaining(advance: Int64, receipts: [Int64]) throws -> [Int64] {
        guard advance > 0 else { throw FinanceError.invalid }
        var remaining = advance, values = [advance]
        for receipt in receipts {
            guard receipt > 0, receipt <= remaining else { throw FinanceError.invalid }
            remaining -= receipt
            values.append(remaining)
        }
        return values
    }

    struct Month: Sendable {
        let income, unpaid, extra: Int64
    }

    static func forecast(opening: Int64, months: [Month]) throws -> [Int64] {
        var cash = opening
        return try months.map { month in
            guard min(month.income, month.unpaid, month.extra) >= 0 else { throw FinanceError.invalid }
            cash = try checked(Decimal(cash) + Decimal(month.income) - Decimal(month.unpaid) - Decimal(month.extra))
            return cash
        }
    }

    static func dueDate(year: Int, month: Int, anchor: Int) throws -> String {
        guard (1...31).contains(anchor) else { throw FinanceError.invalid }
        for day in stride(from: anchor, through: 1, by: -1) {
            let date = String(format: "%04d-%02d-%02d", year, month, day)
            if validDate(date) { return date }
        }
        throw FinanceError.invalid
    }

    static func budget(cap: Int64, prior: Int64?, spent: Int64) throws -> Int64 {
        guard cap >= 0 else { throw FinanceError.invalid }
        return try checked(Decimal(cap) + Decimal(max(0, prior ?? 0)) - Decimal(spent))
    }
}

struct Position: Sendable {
    private(set) var units: Int64 = 0
    private(set) var cost: Int64 = 0
    private(set) var realized: Int64 = 0

    // Units share the instrument's fixed scale. Gross is the actual execution value in minor units.
    mutating func buy(quantity: Int64, gross: Int64, fee: Int64) throws {
        guard quantity > 0, gross > 0, fee >= 0 else { throw FinanceError.invalid }
        let next = try checked(Decimal(units) + Decimal(quantity))
        cost = try checked(Decimal(cost) + Decimal(gross) + Decimal(fee))
        units = next
    }

    mutating func sell(quantity: Int64, gross: Int64, fee: Int64) throws {
        guard quantity > 0, quantity <= units, gross > 0, fee >= 0 else { throw FinanceError.invalid }
        let basis = try FinanceAnalysis.scale(cost, by: quantity, over: units)
        realized = try checked(Decimal(realized) + Decimal(gross) - Decimal(fee) - Decimal(basis))
        cost -= basis
        units -= quantity
    }
}
