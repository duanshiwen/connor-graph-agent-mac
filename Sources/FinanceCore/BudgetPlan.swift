import Foundation

struct BudgetPlan: Codable, Equatable, Sendable {
    let id, category, from: String
    let limits: [String]
    let carry: Bool
    let threshold: Int

    struct Row: Equatable, Sendable {
        let month: String
        let available, spent, remaining: Int64
        let hit: Bool
        let ids: [String]
    }

    private func periods() throws -> [(String, Int64)] {
        guard let uuid = UUID(uuidString: id), uuid.uuidString.lowercased() == id,
              uuid.uuid.6 >> 4 == 4, uuid.uuid.8 >> 6 == 2, !category.isEmpty,
              validDate(from), from.hasSuffix("-01"), (1...120).contains(limits.count),
              (1...100).contains(threshold), let y = Int(from.prefix(4)), let m = Int(from.dropFirst(5).prefix(2))
        else { throw FinanceError.invalid }
        return try limits.enumerated().map { offset, text in
            let month = y * 12 + m - 1 + offset
            guard month < 120000, let amount = Int64(text), amount > 0, String(amount) == text
            else { throw FinanceError.invalid }
            return (String(format: "%04d-%02d", month / 12, month % 12 + 1), amount)
        }
    }

    func budget() throws -> MonthlyBudget {
        let months = try periods()
        guard let first = months.first, let last = months.last else { throw FinanceError.invalid }
        return MonthlyBudget(id: id, firstMonth: first.0, lastMonth: last.0, expense: category == "*" ? nil : category,
                             cap: first.1, carryPositive: carry, plan: self)
    }

    func rows(in ledger: Ledger) throws -> [Row] {
        guard category == "*" || ledger.accounts[category] == .expense else { throw FinanceError.invalid }
        let months = try periods()
        var usage = Dictionary(uniqueKeysWithValues: months.map { ($0.0, Int64.zero) })
        var ids = [String: Set<String>]()
        var seen = [String: Posting]()
        for tx in ledger.transactions {
            if let previous = seen[tx.id] {
                guard previous == tx else { throw FinanceError.duplicate }
                continue
            }
            seen[tx.id] = tx
            let month = String(tx.business_date.prefix(7))
            guard var amount = usage[month] else { continue }
            for entry in tx.entries where ledger.accounts[entry.account] == .expense &&
                (category == "*" || entry.account == category) {
                amount = try checked(Decimal(amount) + Decimal(entry.amount))
                ids[month, default: []].insert(tx.id)
            }
            usage[month] = amount
        }
        var prior: Int64 = 0
        return try months.map { month, limit in
            let available = try checked(Decimal(limit) + Decimal(carry ? max(0, prior) : 0))
            let spent = usage[month] ?? 0
            prior = try checked(Decimal(available) - Decimal(spent))
            // Products need at most 21 decimal digits. Decimal keeps all of them.
            let hit = Decimal(spent) * 100 >= Decimal(available) * Decimal(threshold)
            return Row(month: month, available: available, spent: spent, remaining: prior, hit: hit,
                       ids: (ids[month] ?? []).sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) })
        }
    }
}

extension Journal {
    func budgetHistory(_ id: String) -> [Operation] {
        history.values.filter { $0.command.budget?.budget.id == id }
            .sorted { ($0.sequence ?? 0) < ($1.sequence ?? 0) }
    }

    func validateBudgetRange(_ value: MonthlyBudget) throws {
        for (id, request) in budgetRequests ?? [:] {
            guard let previous = history[request]?.command.budget?.budget else { throw FinanceError.corrupt }
            // Preserve the original replay semantics for legacy fixed budgets.
            guard value.plan != nil || previous.plan != nil else { continue }
            if value.id == id {
                guard value.plan != nil, previous.expense == value.expense,
                      previous.firstMonth == value.firstMonth, previous.lastMonth == value.lastMonth
                else { throw FinanceError.invalid }
            } else if value.expense == previous.expense && value.firstMonth <= previous.lastMonth &&
                        previous.firstMonth <= value.lastMonth {
                throw FinanceError.duplicate
            }
        }
    }
}

extension FinanceService {
    func prepareBudgetPlan(_ plan: BudgetPlan, expectedParent: String?, ledgerRevision: Int) throws -> Preview {
        let journal = try snapshot()
        guard journal.history.count == ledgerRevision, journal.budgetRequests?[plan.id] == expectedParent
        else { throw FinanceError.stale }
        return try prepare(Mutation(requestID: financeID(), bookID: journal.bookID,
                                    currency: journal.ledger.currency, changes: [], budget: journal.budgetRevision(plan.budget())))
    }
}
