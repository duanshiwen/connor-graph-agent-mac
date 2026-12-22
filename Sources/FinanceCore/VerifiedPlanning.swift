import Foundation

struct SavingsGoal: Codable, Equatable, Sendable {
    let id, name: String
    let target, allocated: Int64
    let due: String
}

struct SavingsRevision: Codable, Equatable, Sendable {
    let statement: String
    let account: String
    let revision: Int
    let goals: [SavingsGoal]
    let available: Int64
}

struct VerifiedMonth: Sendable {
    struct Contribution: Sendable {
        let occurrence: PaymentSchedule.Due
        let target,funding: String
        let minor: Int64
    }
    let through: String
    let income, extra, unpaid, closing: Int64
    let contributions: [Contribution]
}

extension Journal {
    private func verifiedCash(_ request: String) throws -> (Reconciliation, Int64) {
        guard let check = history[request]?.command.reconciliation,
              liquid.contains(check.account), ledger.accounts[check.account] == .asset,
              !archived.contains(check.account), check.matches(self) else { throw FinanceError.stale }
        let comparison = try BalanceComparison(self, account: check.account, through: check.through,
                                              balance: check.balance)
        return (check, comparison.book)
    }

    func savingsMutation(statement: String, goals: [SavingsGoal], request: String = financeID()) throws -> Mutation {
        let (check, balance) = try verifiedCash(statement)
        var available = max(0, balance)
        var ids = Set<String>()
        for goal in goals {
            guard let uuid = UUID(uuidString: goal.id), uuid.uuidString.lowercased() == goal.id,
                  uuid.uuid.6 >> 4 == 4, uuid.uuid.8 >> 6 == 2, ids.insert(goal.id).inserted,
                  (1...80).contains(goal.name.unicodeScalars.count),
                  goal.name.unicodeScalars.contains(where: { !$0.properties.isWhitespace }),
                  !goal.name.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }),
                  validDate(goal.due), goal.target > 0, goal.allocated >= 0,
                  goal.allocated <= goal.target, goal.allocated <= available else { throw FinanceError.invalid }
            available -= goal.allocated
        }
        let revision = SavingsRevision(statement: statement, account: check.account, revision: history.count,
                                       goals: goals, available: available)
        return Mutation(requestID: request, bookID: bookID, currency: ledger.currency, changes: [], savings: revision)
    }

    func savingsReview(account: String) -> (history: [SavingsRevision], available: Int64?) {
        let versions = history.values.compactMap { $0.command.savings }.filter { $0.account == account }
            .sorted { $0.revision < $1.revision }
        guard let latest = versions.last, (try? verifiedCash(latest.statement)) != nil else {
            return (versions, nil)
        }
        return (versions, latest.available)
    }

    func verifiedForecast(statement: String, through: String, income: Int64, extra: Int64) throws -> [VerifiedMonth] {
        try verifiedForecast(statements:[statement],through:through,income:income,extra:extra)
    }

    func verifiedForecast(statements:[String],through:String,income:Int64,extra:Int64) throws -> [VerifiedMonth] {
        guard let first=statements.first else { throw FinanceError.invalid }
        let (check,initial)=try verifiedCash(first)
        var funding:Set<String>=[check.account]
        var total=Decimal(initial)
        for id in statements.dropFirst() {
            let (other,value)=try verifiedCash(id)
            guard other.through==check.through,funding.insert(other.account).inserted else { throw FinanceError.invalid }
            total+=Decimal(value)
        }
        let balance=try checked(total)
        guard validDate(through), through > check.through, income >= 0, extra >= 0,
              let year = Int(check.through.prefix(4)), let month = Int(check.through.dropFirst(5).prefix(2))
        else { throw FinanceError.invalid }
        var items: [String: [VerifiedMonth.Contribution]] = [:]
        for id in (scheduleRequests ?? [:]).keys.sorted() {
            guard let review = try scheduleReview(id), funding.contains(review.schedule.plan.funding) else { continue }
            let plan = review.schedule.plan
            for due in review.schedule.occurrences where due.due > check.through && due.due <= through {
                guard !review.stale.contains(due.id) else { throw FinanceError.stale }
                items[String(due.due.prefix(7)), default: []].append(
                    .init(occurrence: due, target: plan.target,funding:plan.funding, minor: plan.minor))
            }
        }
        var result = [VerifiedMonth]()
        var current = balance
        var index = year * 12 + month - 1
        while index < 120000 {
            let last = try FinanceAnalysis.dueDate(year: index / 12, month: index % 12 + 1, anchor: 31)
            index += 1
            if last == check.through { continue }
            guard last <= through else { throw FinanceError.invalid }
            let contributions = items[String(last.prefix(7))] ?? []
            let unpaid = try contributions.filter { $0.occurrence.unpaid }.reduce(Int64(0)) {
                try checked(Decimal($0) + Decimal($1.minor))
            }
            let (gross, overflowIncome) = current.addingReportingOverflow(income)
            let (net, overflowExtra) = gross.subtractingReportingOverflow(extra)
            let (closing, overflowPlan) = net.subtractingReportingOverflow(unpaid)
            guard !overflowIncome, !overflowExtra, !overflowPlan else { throw FinanceError.overflow }
            current = closing
            result.append(.init(through: last, income: income, extra: extra, unpaid: unpaid,
                                closing: current, contributions: contributions))
            if last == through { return result }
        }
        throw FinanceError.invalid
    }
}

extension FinanceService {
    func prepareSavings(statement: String, goals: [SavingsGoal]) throws -> Preview {
        try prepare(snapshot().savingsMutation(statement: statement, goals: goals))
    }

    func verifiedForecast(statement: String, through: String, income: Int64, extra: Int64) throws -> [VerifiedMonth] {
        try verifiedForecast(statements:[statement],through:through,income:income,extra:extra)
    }

    func verifiedForecast(statements:[String],through:String,income:Int64,extra:Int64) throws -> [VerifiedMonth] {
        let result = try snapshot().verifiedForecast(statements:statements,through:through,income:income,extra:extra)
        _ = try snapshot()
        return result
    }
}
