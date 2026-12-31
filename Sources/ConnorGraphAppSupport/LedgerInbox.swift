import Foundation

enum LedgerInbox {
    struct Budget: Sendable {
        let id: String
        let name: String
        let start: String
        let end: String
        let level: Int
        let remaining: String
        let currency: String
        let revision: String
    }

    static func current(_ service: AccountLedgerService,_ owner: String,_ book: String,_ zone: String) throws -> [Budget] {
        try service.store.inContext(expected: owner) {
            let text = AccountLedgerContract.text
            guard let root = try service.store.get(collection: "finance_books",id: book),
                  root["archived"] != .bool(true),text(root,"timeZone") == zone,
                  try !service.store.hasPendingLedgerSync(),let tz = TimeZone(identifier: zone) else { return [] }
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = tz
            formatter.dateFormat = "yyyy-MM-dd"
            let day = formatter.string(from: Date())
            let plans = try service.store.list(collection: "finance_plans",bookID: book)
            var results: [Budget] = []
            for plan in plans where AccountLedgerBudget.isBudget(collection: "finance_plans",value: plan)
                && plan["archived"] != .bool(true) && text(plan,"fromDate") <= day && day < text(plan,"toExclusive") {
                let id = text(plan,"id")
                let view = try service.budgetPreview(bookID: book,id: id,limit: 1)
                guard view["recordedAmountsComplete"] == .bool(true),let points = Decimal(string: text(view,"usageBasisPoints")),points >= 8000 else { continue }
                results.append(Budget(id: id,name: text(plan,"name"),start: text(plan,"fromDate"),end: text(plan,"toExclusive"),
                    level: points >= 10000 ? 100 : 80,remaining: text(view,"remainingMinor"),currency: text(root,"currency"),revision: text(plan,"revisionId")))
            }
            return results
        }
    }

    static func publish(runtime: AccountLedgerRuntime,identity: AppUserIdentityStore,owner: String) async throws {
        guard let account = await identity.currentUser?.id,runtime.contextStamp == owner else { return }
        let response = try await identity.ledgerContact(LedgerContactRequest(account: account,action: "status",book: "",zone: "",version: 0))
        let state = response.state
        guard state.threshold,!state.paused else { return }
        let store = runtime.service.store
        for budget in try current(runtime.service,owner,state.book,state.zone) where state.onlyBudget.isEmpty || state.onlyBudget == budget.id {
            guard runtime.contextStamp == owner,try !store.hasPendingLedgerSync(),
                  let plan = try store.get(collection: "finance_plans",id: budget.id),
                  AccountLedgerContract.text(plan,"revisionId") == budget.revision else { return }
            let request = LedgerContactRequest(account: account,action: "threshold",book: state.book,zone: state.zone,
                version: state.version,budget: budget.id,period: budget.start,level: budget.level,end: budget.end)
            _ = try await identity.ledgerContact(request)
        }
    }
}
