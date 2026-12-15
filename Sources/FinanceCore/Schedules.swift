import Foundation

struct MonthlyPlan: Codable, Sendable, Equatable {
    let id, version, anchor, through: String
    let currency: Currency
    let minor: Int64
    let funding, target, reminderDevice: String
    let leadDays: Int

    func dates() throws -> [String] {
        guard !id.isEmpty, let v = Int64(version), v > 0, String(v) == version,
              validDate(anchor), validDate(through), anchor <= through, minor > 0,
              !reminderDevice.isEmpty, (0...365).contains(leadDays),
              let year = Int(anchor.prefix(4)), let month = Int(anchor.dropFirst(5).prefix(2)),
              let day = Int(anchor.suffix(2)) else { throw FinanceError.invalid }
        var result = [String]()
        var offset = year * 12 + month - 1
        while offset < 10_000 * 12 {
            let date = try FinanceAnalysis.dueDate(year: offset / 12, month: offset % 12 + 1, anchor: day)
            if date > through { break }
            result.append(date)
            offset += 1
        }
        return result
    }
}

struct PaymentSchedule: Codable, Sendable, Equatable {
    struct Identity: Hashable, Codable, Sendable {
        let plan, version, original: String
    }
    struct Due: Codable, Sendable, Equatable {
        let id: Identity
        var due: String
        var skipped = false
        var matched: String?
        var notified = false
        var unpaid: Bool { !skipped && matched == nil }
    }
    enum Action: Sendable {
        case match(String), unmatch, postpone(String), skip
    }

    let plan: MonthlyPlan
    private(set) var occurrences: [Due]

    init(_ plan: MonthlyPlan) throws {
        self.plan = plan
        occurrences = try plan.dates().map {
            Due(id: Identity(plan: plan.id, version: plan.version, original: $0), due: $0)
        }
    }

    func validate(in journal: Journal) throws {
        guard plan.currency == journal.ledger.currency, journal.ledger.accounts[plan.funding] == .asset,
              let kind = journal.ledger.accounts[plan.target], kind == .expense || kind == .liability,
              try plan.dates() == occurrences.map({ $0.id.original }) else { throw FinanceError.invalid }
        var used = Set<String>()
        for occurrence in occurrences {
            guard occurrence.id.plan == plan.id, occurrence.id.version == plan.version,
                  validDate(occurrence.due), occurrence.due >= occurrence.id.original else { throw FinanceError.invalid }
            if let id = occurrence.matched {
                guard !occurrence.skipped, used.insert(id).inserted else { throw FinanceError.duplicate }
                try validateMatch(id, in: journal)
            }
        }
    }

    private func validateMatch(_ id: String, in journal: Journal) throws {
        let ledger = journal.ledger
        guard let tx = ledger.transactions.first(where: { $0.id == id }), tx.original_tx_id == nil else {
            throw FinanceError.stale
        }
        try tx.validate(ledger.accounts)
        let payment = tx.entries.filter { $0.account == plan.funding }
        guard payment.count == 1, payment[0].amount == -plan.minor,
              tx.entries.contains(where: { $0.account == plan.target }),
              tx.entries.filter({ $0.account != plan.funding }).allSatisfy({
                  $0.amount > 0 && ($0.account == plan.target ||
                      (ledger.accounts[plan.target] == .liability && ledger.accounts[$0.account] == .expense))
              }) else { throw FinanceError.invalid }
    }

    mutating func apply(_ action: Action, original: String, in journal: Journal) throws {
        guard let i = occurrences.firstIndex(where: { $0.id.original == original }) else { throw FinanceError.invalid }
        var next = self
        switch action {
        case .match(let id):
            guard occurrences[i].unpaid else { throw FinanceError.stale }
            next.occurrences[i].matched = id
        case .unmatch:
            guard occurrences[i].matched != nil else { throw FinanceError.stale }
            next.occurrences[i].matched = nil
        case .postpone(let day):
            guard occurrences[i].unpaid, validDate(day), day > occurrences[i].due else { throw FinanceError.invalid }
            next.occurrences[i].due = day
        case .skip:
            guard occurrences[i].unpaid else { throw FinanceError.stale }
            next.occurrences[i].skipped = true
        }
        try next.validate(in: journal)
        self = next
    }

    func unpaid(month: String? = nil) throws -> Int64 {
        let count = occurrences.filter { $0.unpaid && (month == nil || String($0.due.prefix(7)) == month) }.count
        return try checked(Decimal(plan.minor) * Decimal(count))
    }

    func dueCards(on day: String) throws -> [Due] {
        guard validDate(day) else { throw FinanceError.invalid }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let p = day.split(separator: "-").compactMap { Int($0) }
        guard let today = calendar.date(from: DateComponents(year: p[0], month: p[1], day: p[2])),
              let end = calendar.date(byAdding: .day, value: plan.leadDays, to: today) else { throw FinanceError.invalid }
        let until = calendar.dateComponents([.year, .month, .day], from: end)
        let cutoff = String(format: "%04d-%02d-%02d", min(9999, until.year!), until.month!, until.day!)
        return occurrences.filter { $0.unpaid && $0.due <= cutoff }
    }

    mutating func reminders(on day: String, device: String, allowed: Bool) throws -> [Identity] {
        guard allowed, plan.reminderDevice == device else { return [] }
        let ids = try dueCards(on: day).filter { !$0.notified && $0.due >= day }.map(\.id)
        let selected = Set(ids)
        for i in occurrences.indices where selected.contains(occurrences[i].id) {
            occurrences[i].notified = true
        }
        return ids
    }
}

extension FinanceAnalysis {
    static func monthlyBudget(cap: Int64, spent: [Int64], carryPositive: Bool = false) throws -> [Int64] {
        var result = [Int64]()
        for amount in spent {
            result.append(try budget(cap: cap, prior: carryPositive ? result.last : nil, spent: amount))
        }
        return result
    }
}
