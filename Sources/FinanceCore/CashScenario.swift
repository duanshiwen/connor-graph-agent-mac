import Foundation

struct CashScenario: Codable, Equatable, Sendable {
    struct Item: Codable, Equatable, Sendable {
        enum Kind: String, Codable, Sendable, CaseIterable { case income, expense, repayment, extra, transfer, allocation }
        let id: String
        let kind: Kind
        let amount: String
        let settled: Bool
    }
    struct Projection: Equatable, Sendable {
        let balances: [Int64]
        var firstShortfall: Int? { balances.firstIndex(where: { $0 < 0 }).map { $0 + 1 } }
    }
    let id, name: String
    let currency: Currency
    let opening: String
    let verified: Bool
    let months: [[Item]]

    func project() throws -> Projection {
        func valid(_ s: String) -> Bool {
            guard let uuid = UUID(uuidString: s), s == uuid.uuidString.lowercased() else { return false }
            return uuid.uuid.6 >> 4 == 4 && uuid.uuid.8 >> 6 == 2
        }
        guard verified, valid(id), (1...120).contains(months.count),
              (1...80).contains(name.unicodeScalars.count), !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              name.unicodeScalars.allSatisfy({ $0.value >= 32 && $0.value != 127 }),
              var cash = Int64(opening), cash != .min, String(cash) == opening else { throw FinanceError.invalid }
        var seen = Set<String>()
        let balances = try months.map { month -> Int64 in
            for item in month {
                guard seen.count < 10000, valid(item.id), seen.insert(item.id).inserted,
                      let amount = Int64(item.amount), amount > 0, String(amount) == item.amount
                else { throw FinanceError.invalid }
                guard !item.settled, item.kind != .transfer, item.kind != .allocation else { continue }
                let change = item.kind == .income ? amount : -amount
                cash = try checked(Decimal(cash) + Decimal(change))
            }
            return cash
        }
        return Projection(balances: balances)
    }

    func difference(to alternative: Self) throws -> [Int64] {
        guard currency == alternative.currency, months.count == alternative.months.count else { throw FinanceError.invalid }
        return try zip(project().balances, alternative.project().balances).map {
            try checked(Decimal($1) - Decimal($0))
        }
    }
}

struct CashScenarioRevision: Codable, Equatable, Sendable {
    let scenario: CashScenario
    let parent: String?
}

extension Journal {
    func scenarioHistory(_ id: String) -> [Operation] {
        history.values.filter { $0.command.scenario?.scenario.id == id }
            .sorted { ($0.sequence ?? 0) < ($1.sequence ?? 0) }
    }
}

extension FinanceService {
    func prepareScenario(_ scenario: CashScenario, expectedHead: String?) throws -> Preview {
        let journal = try snapshot()
        return try prepare(Mutation(requestID: financeID(), bookID: journal.bookID, currency: journal.ledger.currency,
                                    changes: [], scenario: CashScenarioRevision(scenario: scenario, parent: expectedHead)))
    }
}
