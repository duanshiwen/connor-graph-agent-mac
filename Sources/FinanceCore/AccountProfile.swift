import Foundation

struct AccountProfile: Codable, Equatable, Sendable {
    let id: String
    var kind: AccountKind
    var alias, suffix, day: String
    var balance: String?
    var liquid: Bool
    var statementDay: Int?
    var dueDay: Int?

    var cardDetails: String {
        let statement=statementDay.map(String.init) ?? "未填"
        let due=dueDay.map(String.init) ?? "未填"
        return "账单日 "+statement+" · 到期日 "+due
    }

    var label: String { suffix.isEmpty ? alias : alias + " · " + suffix }

    func opening(_ request: String, in journal: Journal, legacy: Bool = false) throws -> [Revision] {
        guard let uuid = UUID(uuidString: id), uuid.uuidString.lowercased() == id,
              uuid.uuid.6 >> 4 == 4, uuid.uuid.8 >> 6 == 2,
              kind == .asset || kind == .liability, !liquid || kind == .asset,
              (statementDay == nil && dueDay == nil) || (!legacy && kind == .liability),
              [statementDay,dueDay].compactMap({ $0 }).allSatisfy({ (1...31).contains($0) }),
              (1...80).contains(alias.unicodeScalars.count),
              alias.unicodeScalars.contains(where: { legacy ? $0.value != 32 : !$0.properties.isWhitespace }),
              alias.unicodeScalars.allSatisfy({ $0.value >= 32 && $0.value != 127 }),
              suffix.isEmpty || (suffix.utf8.count == 4 && suffix.utf8.allSatisfy({ (48...57).contains($0) })),
              validDate(day), day < "9999-12-31" else { throw FinanceError.invalid }
        guard legacy || (journal.ledger.accounts["opening"] == .equity && !journal.archived.contains("opening"))
        else { throw FinanceError.invalid }
        guard let balance else { return [] }
        guard let amount = Int64(balance), String(amount) == balance, amount != .min else { throw FinanceError.invalid }
        if amount == 0 { return [] }
        guard journal.ledger.accounts["opening"] == .equity, !journal.archived.contains("opening") else { throw FinanceError.invalid }
        let value = kind == .asset ? amount : -amount
        let entries = try [Entry(id, value), Entry("opening", -value)].sorted { $0.amount > $1.amount }
        let tx = Posting(id: legacy ? request : id, business_date: day, entries: entries)
        return [Revision(txID: tx.id, parent: nil, replacement: tx)]
    }
}

struct AccountRevision: Codable, Equatable, Sendable {
    let profile: AccountProfile
    let archived: Bool
    let parent: String?
    let revision: Int
    // Missing only in earlier local histories that used the request ID for the opening.
    var openingRule: String? = "account-id-v2"
}

extension Journal {
    func accountProfile(_ id: String) -> AccountRevision? {
        guard let request = accountRequests?[id] else { return nil }
        return history[request]?.command.account
    }

    func accountLabel(_ id: String) -> String { accountProfile(id)?.profile.label ?? id }

    func accountMutation(_ value: AccountRevision, request: String, replaying: Bool = false) throws -> Mutation {
        let profile = value.profile
        let legacy = replaying && value.openingRule == nil
        guard legacy || value.openingRule == "account-id-v2" else { throw FinanceError.unsupported }
        guard value.revision == history.count, value.parent == accountRequests?[profile.id] else { throw FinanceError.stale }
        let entries = try profile.opening(request, in: self, legacy: legacy)
        if let prior = accountProfile(profile.id)?.profile {
            guard prior.kind == profile.kind, prior.balance == profile.balance, prior.day == profile.day,
                  prior.liquid == profile.liquid else { throw FinanceError.invalid }
        } else {
            guard value.parent == nil, !value.archived, ledger.accounts[profile.id] == nil,
                  heads[legacy ? request : profile.id] == nil, initialAccounts != nil else { throw FinanceError.invalid }
        }
        return Mutation(requestID: request, bookID: bookID, currency: ledger.currency,
                        changes: value.parent == nil ? entries : [], account: value)
    }
}

extension FinanceService {
    func prepareAccount(_ revision: AccountRevision, book: String) throws -> Preview {
        let journal = try snapshot()
        guard journal.bookID == book else { throw FinanceError.denied }
        return try prepare(journal.accountMutation(revision, request: financeID()))
    }
}
