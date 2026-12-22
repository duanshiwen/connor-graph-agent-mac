import Foundation
#if canImport(CryptoKit)
import CryptoKit
#endif

func financeID() -> String { UUID().uuidString.lowercased() }

struct Revision: Codable, Sendable, Equatable {
    let txID: String
    let parent: String?
    let replacement: Posting?
}

struct OriginalLink: Codable, Sendable, Equatable {
    let document, transaction, head: String
    let revision: Int
    let attaching: Bool
}

struct Mutation: Codable, Sendable, Equatable {
    let requestID: String
    let bookID: String
    let currency: Currency
    let changes: [Revision]
    var originalLink: OriginalLink? = nil
    var bankEvidence: [BankEvidence]? = nil
    var report: MonthReport? = nil
    var schedule: ScheduleRevision? = nil
    var budget: BudgetRevision? = nil
    var claims: ClaimRevision? = nil
    var walletImport: WalletReceipt? = nil
    var reconciliation: Reconciliation? = nil
    var adjustment: Reconciliation? = nil
    var scenario: CashScenarioRevision? = nil
    var observation: WatchRevision? = nil
    var withdrawal: ImportWithdrawal? = nil
    var preferences: PreferenceRevision? = nil
    var account: AccountRevision? = nil
    var savings: SavingsRevision? = nil
    var investment: Investment? = nil
    var paymentStatus: PaymentStatus? = nil
    var bankPair: BankPair? = nil
}

struct Journal: Codable, Sendable {
    struct Operation: Codable, Sendable {
        let id: String
        let time: Date
        let command: Mutation
        let reversals: [Posting]
        let sequence: Int?
    }

    private(set) var initialAccounts: [String: AccountKind]?
    private(set) var accountRequests: [String: String]?
    private(set) var protectedOpenings: Set<String>?
    var retiredOriginalIDs:Set<String>?
    var unavailableOriginalIDs:Set<String>?
    let schemaVersion: String
    let bookID: String
    var ledger: Ledger
    var liquid: Set<String>
    var unknown: Set<String> = []
    var openingDates: [String: String] = [:]
    var archived: Set<String> = []
    private(set) var scheduleRequests: [String: String]?
    private(set) var budgetRequests: [String: String]?
    private(set) var scenarioHeads: [String: String]?
    private(set) var watchRequests: [String: String]?
    private(set) var claimHead: String?
    private(set) var claimRevisionID: String?
    private(set) var heads = [String: String]()
    private(set) var history = [String: Operation]()
    private(set) var pendingSeal = [String]()

    init(currency: Currency, timezone: String, accounts: [String: AccountKind], liquid: Set<String>, bookID: String = financeID()) {
        schemaVersion = "1"
        initialAccounts = accounts
        self.bookID = bookID
        ledger = Ledger(currency: currency, timezone: timezone, accounts: accounts, transactions: [])
        self.liquid = liquid
    }

    func summary() throws -> Statement {
        try ledger.statement(from: "0001-01-01", until: "9999-12-31", liquid: liquid, unknown: unknown)
    }

    mutating func apply(_ mutation: Mutation, sync: Bool, operationID: String = financeID(),
                        validatedStatement: (Statement) -> Void = { _ in }) throws -> String {
        try applyOperation(mutation, sync: sync, operationID: operationID, replaying: false,
                           validatedStatement: validatedStatement)
    }

    private mutating func applyOperation(_ mutation: Mutation, sync: Bool, operationID: String, replaying: Bool,
                                         validatedStatement: (Statement) -> Void = { _ in }) throws -> String {
        guard schemaVersion == "1" else { throw FinanceError.unsupported }
        guard mutation.bookID == bookID, mutation.currency == ledger.currency,
              !mutation.requestID.isEmpty, (mutation.paymentStatus != nil || mutation.investment != nil || mutation.originalLink != nil || mutation.bankEvidence != nil || !mutation.changes.isEmpty || mutation.reconciliation != nil || mutation.claims != nil ||
                 mutation.schedule != nil || mutation.budget != nil || mutation.report != nil || mutation.scenario != nil ||
                 mutation.observation != nil || mutation.preferences != nil || mutation.account != nil || mutation.savings != nil)
        else { throw FinanceError.denied }
        if let existing = history[mutation.requestID] {
            guard existing.command == mutation else { throw FinanceError.duplicate }
            return existing.id
        }

        if let item=mutation.paymentStatus {
            guard !sync,ledger.currency == .CNY, item.valid,item.revision==history.count,
                  mutation==Mutation(requestID:mutation.requestID,bookID:bookID,currency:.CNY,changes:[],paymentStatus:item),
                  !ledger.transactions.contains(where:{ $0.strong_key==item.key }),
                  recordedPayments[item.key]?.state != item.state else { throw FinanceError.stale }
        }
        try checkBankPair(mutation,sync:sync)
        try checkRefundHolds(mutation,sync:sync)
        if mutation.changes.contains(where: { $0.replacement?.initialLabelIDs != nil }) {
            guard mutation.changes.count == 1, let change = mutation.changes.first, change.parent == nil,
                  heads[change.txID] == nil, let ids = change.replacement?.initialLabelIDs,
                  (1...100).contains(ids.count), ids == Set(ids).sorted(),
                  mutation == Mutation(requestID:mutation.requestID, bookID:bookID, currency:ledger.currency, changes:mutation.changes),
                  let labels = preferences.labels, labels.links.count + ids.count <= 4096,
                  Set(ids).isSubset(of: Set(labels.items.filter { !$0.archived }.map(\.id))),
                  !labels.links.contains(where: { $0.transaction == change.txID })
            else { throw FinanceError.stale }
        }
        if let item = mutation.investment {
            guard !sync, try investmentMutation(item, request: mutation.requestID) == mutation else {
                throw FinanceError.denied
            }
        }
        if let savings = mutation.savings {
            guard !sync, try savingsMutation(statement: savings.statement, goals: savings.goals,
                                             request: mutation.requestID) == mutation else { throw FinanceError.stale }
            history[mutation.requestID] = Operation(id: operationID, time: Date(), command: mutation,
                                                     reversals: [], sequence: history.count + 1)
            return operationID
        }
        if let revision = mutation.account {
            guard !sync, try accountMutation(revision, request: mutation.requestID, replaying: replaying) == mutation
            else { throw FinanceError.denied }
            var next = self
            let profile = revision.profile
            if revision.parent == nil {
                var accounts = ledger.accounts
                accounts[profile.id] = profile.kind
                next.ledger = Ledger(currency: ledger.currency, timezone: ledger.timezone, accounts: accounts,
                                     transactions: ledger.transactions + mutation.changes.compactMap(\.replacement))
                next.openingDates[profile.id] = profile.day
                if profile.liquid { next.liquid.insert(profile.id) }
                if profile.balance == nil { next.unknown.insert(profile.id) }
                if let opening = mutation.changes.first {
                    next.heads[opening.txID] = operationID
                    if next.protectedOpenings == nil { next.protectedOpenings = [] }
                    next.protectedOpenings?.insert(opening.txID)
                }
            }
            if revision.archived { next.archived.insert(profile.id) } else { next.archived.remove(profile.id) }
            if next.accountRequests == nil { next.accountRequests = [:] }
            next.accountRequests?[profile.id] = mutation.requestID
            next.history[mutation.requestID] = Operation(id: operationID, time: Date(), command: mutation,
                                                         reversals: [], sequence: history.count + 1)
            validatedStatement(try next.summary())
            self = next
            return operationID
        }
        if let revision = mutation.preferences {
            guard !sync, mutation == Mutation(requestID: mutation.requestID, bookID: bookID, currency: ledger.currency,
                                             changes: [], preferences: revision) else { throw FinanceError.denied }
            guard revision.parent == preferenceHistory.first?.id else { throw FinanceError.stale }
            try revision.snapshot.validate(in: self)
            history[mutation.requestID] = Operation(id: operationID, time: Date(), command: mutation,
                                                    reversals: [], sequence: history.count + 1)
            return operationID
        }
        if let batch = mutation.withdrawal {
            guard !sync, batch.revision == history.count,
                  try withdrawal(batch.batch, request: mutation.requestID).command == mutation
            else { throw FinanceError.stale }
        }
        if let revision = mutation.observation {
            guard !sync, mutation == Mutation(requestID: mutation.requestID, bookID: bookID, currency: ledger.currency,
                                             changes: [], observation: revision) else { throw FinanceError.denied }
            let next = revision.snapshot
            try next.validate()
            let current = currentWatch(next.id)
            guard current?.id == revision.parent else { throw FinanceError.stale }
            if let old = current?.command.observation?.snapshot {
                guard old.market == next.market, old.instrument == next.instrument, old.currency == next.currency
                else { throw FinanceError.invalid }
            } else {
                for request in (watchRequests ?? [:]).values {
                    guard let other = history[request]?.command.observation?.snapshot else { throw FinanceError.corrupt }
                    guard other.market != next.market || other.instrument != next.instrument else { throw FinanceError.duplicate }
                }
            }
            if watchRequests == nil { watchRequests = [:] }
            watchRequests?[next.id] = mutation.requestID
            history[mutation.requestID] = Operation(id: operationID, time: Date(), command: mutation,
                                                    reversals: [], sequence: history.count + 1)
            return operationID
        }
        if let revision = mutation.scenario {
            let value = revision.scenario
            guard !sync, value.currency == ledger.currency,
                  mutation == Mutation(requestID: mutation.requestID, bookID: bookID, currency: ledger.currency,
                                       changes: [], scenario: revision) else { throw FinanceError.denied }
            guard revision.parent == scenarioHeads?[value.id] else { throw FinanceError.stale }
            _ = try value.project()
            if scenarioHeads == nil { scenarioHeads = [:] }
            scenarioHeads?[value.id] = operationID
            history[mutation.requestID] = Operation(id: operationID, time: Date(), command: mutation,
                                                    reversals: [], sequence: history.count + 1)
            return operationID
        }
        if let link = mutation.originalLink {
            guard !sync, mutation.changes.isEmpty, mutation.bankEvidence == nil,
                  mutation.claims == nil, mutation.schedule == nil, mutation.budget == nil,
                  mutation.reconciliation == nil, mutation.adjustment == nil, mutation.walletImport == nil,
                  mutation.report == nil,
                  try originalChange(link.document, transaction: link.transaction, attaching: link.attaching) == link
            else { throw FinanceError.stale }
            history[mutation.requestID] = Operation(id: operationID, time: Date(), command: mutation,
                                                    reversals: [], sequence: history.count + 1)
            return operationID
        }
        if let rows = mutation.bankEvidence {
            guard !sync, mutation.report == nil, mutation.claims == nil, mutation.schedule == nil,
                  mutation.budget == nil, mutation.reconciliation == nil, mutation.adjustment == nil,
                  mutation.currency == .CNY, !rows.isEmpty else { throw FinanceError.denied }
            try validateBankEvidence(rows, for: mutation)
        }
        if let report = mutation.report {
            guard !sync, mutation.changes.isEmpty, mutation.claims == nil, mutation.reconciliation == nil,
                  mutation.walletImport == nil, mutation.adjustment == nil, mutation.schedule == nil, mutation.budget == nil,
                  report.id == mutation.requestID, try monthReport(report.inputs, id: report.id) == report
            else { throw FinanceError.stale }
            history[mutation.requestID] = Operation(id: operationID, time: Date(), command: mutation, reversals: [], sequence: history.count + 1)
            return operationID
        }
        if let revision = mutation.schedule, let paid = revision.paid {
            guard !sync, operationID == paid.operation else { throw FinanceError.stale }
            let expected: Mutation
            if paid.reversed != nil {
                expected = try reversePayment(plan: revision.schedule.plan.id, original: paid.original,
                                              request: mutation.requestID, operation: operationID)
            } else {
                guard let row = mutation.changes.first?.replacement else { throw FinanceError.stale }
                expected = try paymentMutation(plan: revision.schedule.plan.id, original: paid.original, day: row.business_date,
                      separate: paid.separate, interest: paid.interest, fee: paid.fee, request: mutation.requestID, operation: operationID,
                      transaction: row.id)
            }
            guard expected == mutation else { throw FinanceError.stale }
            var bare = mutation
            bare.schedule = nil
            var staged = self
            _ = try staged.applyOperation(bare, sync: false, operationID: operationID, replaying: replaying,
                                          validatedStatement: validatedStatement)
            if staged.scheduleRequests == nil { staged.scheduleRequests = [:] }
            staged.scheduleRequests?[revision.schedule.plan.id] = mutation.requestID
            staged.history[mutation.requestID] = Operation(id: operationID, time: Date(), command: mutation,
                                                           reversals: staged.history[mutation.requestID]?.reversals ?? [], sequence: staged.history.count)
            self = staged
            return operationID
        }
        if mutation.schedule != nil || mutation.budget != nil {
            guard !sync, mutation.changes.isEmpty, mutation.claims == nil, mutation.reconciliation == nil,
                  mutation.walletImport == nil, mutation.adjustment == nil else { throw FinanceError.denied }
            if let revision = mutation.schedule {
                guard mutation.budget == nil, try scheduleRevision(revision.schedule) == revision else {
                    throw FinanceError.stale
                }
                if scheduleRequests == nil { scheduleRequests = [:] }
                scheduleRequests?[revision.schedule.plan.id] = mutation.requestID
            } else if let revision = mutation.budget {
                guard try budgetRevision(revision.budget) == revision else { throw FinanceError.stale }
                if budgetRequests == nil { budgetRequests = [:] }
                budgetRequests?[revision.budget.id] = mutation.requestID
            }
            history[mutation.requestID] = Operation(id: operationID, time: Date(), command: mutation, reversals: [], sequence: history.count + 1)
            return operationID
        }
        if let revision = mutation.claims {
            guard !sync, mutation == Mutation(requestID: mutation.requestID, bookID: bookID,
                                              currency: ledger.currency, changes: [], claims: revision),
                  try claimRevision(revision.claims) == revision else { throw FinanceError.stale }
            claimHead = operationID
            claimRevisionID = mutation.requestID
            history[mutation.requestID] = Operation(id: operationID, time: Date(), command: mutation, reversals: [], sequence: history.count + 1)
            return operationID
        }
        if let check = mutation.reconciliation {
            guard mutation.changes.isEmpty, !sync, check.matches(self) else { throw FinanceError.stale }
        }
        let op = operationID
        var changed = Set<String>(), reversals = [Posting]()
        var candidate = ledger
        if let adjustment = mutation.adjustment {
            guard !sync, let id = mutation.changes.first?.txID,
                  try adjustment.adjustment(in: self, id: id, request: mutation.requestID) == mutation
            else { throw FinanceError.stale }
            var accounts = ledger.accounts
            accounts[Reconciliation.equity] = .equity
            candidate = Ledger(currency: ledger.currency, timezone: ledger.timezone, accounts: accounts,
                               transactions: ledger.transactions)
        }
        if mutation.adjustment == nil, ledger.accounts[Reconciliation.equity] == .equity,
           mutation.changes.contains(where: { change in
               change.replacement?.entries.contains(where: { $0.account == Reconciliation.equity }) == true
           }) { throw FinanceError.denied }
        let current = Dictionary(uniqueKeysWithValues: ledger.transactions.map { ($0.id, $0) })
        for change in mutation.changes {
            guard history[change.txID]?.command.investment?.trade == nil else { throw FinanceError.denied }
            guard protectedOpenings?.contains(change.txID) != true, accountRequests?[change.txID] == nil,
                  accountRequests == nil || change.replacement?.entries.contains(where: { $0.account == "opening" }) != true
            else { throw FinanceError.denied }
            guard changed.insert(change.txID).inserted, heads[change.txID] == change.parent else {
                throw FinanceError.stale
            }
            if let old = current[change.txID] {
                let lines = try old.entries.map { try Entry($0.account, -$0.amount) }
                reversals.append(Posting(id: old.id, business_date: old.business_date, entries: lines))
            } else if change.replacement == nil { throw FinanceError.stale }
            if let new = change.replacement {
                guard new.id == change.txID, new.business_date < "9999-12-31",
                      new.entries.allSatisfy({ !archived.contains($0.account) &&
                          new.business_date >= (openingDates[$0.account] ?? "0001-01-01") }) else {
                    throw FinanceError.invalid
                }
            }
        }
        candidate.transactions.removeAll { changed.contains($0.id) }
        candidate.transactions += mutation.changes.compactMap(\.replacement)
        validatedStatement(try candidate.statement(from: "0001-01-01", until: "9999-12-31", liquid: liquid, unknown: unknown))
        ledger = candidate
        for id in changed { heads[id] = op }
        history[mutation.requestID] = Operation(id: op, time: Date(), command: mutation, reversals: reversals, sequence: history.count + 1)
        if sync { pendingSeal.append(op) }
        return op
    }

    #if canImport(CryptoKit)
    // Only a projected journal can be finalized, and only for its last operation.
    struct Projection {
        private let value: Journal
        private let operation: Operation
        private let slot: Range<Int>
        private let marker: Data
        private let sealed: AES.GCM.SealedBox
        let revision: Int

        init(_ value: Journal, request: String, revision: Int, key: SymmetricKey, digest: Data) throws {
            guard let operation = value.history[request], operation.sequence == revision + 1,
                  value.history.count == revision + 1 else { throw FinanceError.stale }
            let encoder = JSONEncoder()
            let token = financeID()
            // Only the date at this exact coding path can emit the random token.
            // Every other date keeps the journal's default reference-date encoding.
            encoder.dateEncodingStrategy = .custom { date, encoder in
                if encoder.codingPath.map(\.stringValue) == ["history", request, "time"] {
                    var container = encoder.singleValueContainer()
                    try container.encode(token)
                } else { try date.encode(to: encoder) }
            }
            var bytes = try encoder.encode(value)
            defer { bytes.resetBytes(in: bytes.indices) }
            let marker = try JSONEncoder().encode(token)
            guard let slot = bytes.range(of: marker), bytes.range(of: marker, options: .backwards) == slot
            else { throw FinanceError.corrupt }
            self.sealed = try AES.GCM.seal(bytes, using: key, authenticating: digest)
            self.marker = marker
            self.slot = slot
            self.value = value
            self.operation = operation
            self.revision = revision
        }

        func finalize(_ command: Mutation, at date: Date, key: SymmetricKey, digest: Data,
                      binding: Data) throws -> (journal: Journal, id: String, bytes: Data) {
            guard operation.command == command else { throw FinanceError.stale }
            var bytes = try AES.GCM.open(sealed, using: key, authenticating: digest)
            defer { bytes.resetBytes(in: bytes.indices) }
            guard bytes.startIndex <= slot.lowerBound, slot.upperBound <= bytes.endIndex,
                  bytes[slot].elementsEqual(marker) else { throw FinanceError.corrupt }
            bytes.replaceSubrange(slot, with: try JSONEncoder().encode(date))
            guard let output = try AES.GCM.seal(bytes, using: key, authenticating: binding).combined
            else { throw FinanceError.corrupt }
            var next = value
            next.history[command.requestID] = Operation(id: operation.id, time: date, command: operation.command,
                                                       reversals: operation.reversals, sequence: operation.sequence)
            return (next, operation.id, output)
        }
    }
    #endif
}

extension Journal {
    // Replay into an isolated value; never treat imported heads or cached
    // balances as authoritative. Pre-sequence local v1 operations are tried
    // in their original timestamp order and still must pass every check.
    func verifiedReplay() throws -> Journal {
        guard schemaVersion == "1", !bookID.isEmpty,
              Set(history.values.map(\.id)).count == history.count,
              Set(pendingSeal).count == pendingSeal.count,
              openingDates.allSatisfy({ ledger.accounts[$0.key] != nil && validDate($0.value) }),
              archived.isSubset(of: ledger.accounts.keys) else { throw FinanceError.corrupt }
        var result = self
        result.ledger = Ledger(currency: ledger.currency, timezone: ledger.timezone,
                               accounts: initialAccounts ?? ledger.accounts, transactions: [])
        result.heads = [:]
        // The account chart at replay start must exclude later created accounts.
        for id in (accountRequests ?? [:]).keys {
            guard initialAccounts?[id] == nil else { throw FinanceError.corrupt }
            result.liquid.remove(id)
            result.unknown.remove(id)
            result.archived.remove(id)
            result.openingDates[id] = nil
        }
        result.accountRequests = nil
        result.protectedOpenings = nil
        result.history = [:]
        result.pendingSeal = []
        result.scheduleRequests = nil
        result.budgetRequests = nil
        result.scenarioHeads = nil
        result.watchRequests = nil
        result.claimHead = nil
        result.claimRevisionID = nil
        let queued = Set(pendingSeal)
        let ordered = history.values.sorted {
            ($0.sequence ?? 0, $0.time, $0.id) < ($1.sequence ?? 0, $1.time, $1.id)
        }
        for (i, entry) in ordered.enumerated() {
            let request = entry.command.requestID
            guard !entry.id.isEmpty, history[request]?.id == entry.id,
                  entry.sequence == nil || entry.sequence == i + 1 else { throw FinanceError.corrupt }
            let op = try result.applyOperation(entry.command, sync: queued.contains(entry.id), operationID: entry.id,
                                               replaying: true)
            guard op == entry.id, result.history[request]?.reversals == entry.reversals else { throw FinanceError.corrupt }
            result.history[request] = entry
        }
        guard result.ledger == ledger, result.heads == heads, result.pendingSeal == pendingSeal,
              result.accountRequests == accountRequests, result.protectedOpenings == protectedOpenings,
              result.liquid == liquid, result.unknown == unknown, result.archived == archived,
              result.openingDates == openingDates,
              result.scheduleRequests == scheduleRequests, result.budgetRequests == budgetRequests,
              result.scenarioHeads == scenarioHeads,
              result.watchRequests == watchRequests,
              result.claimHead == claimHead, result.claimRevisionID == claimRevisionID,
              try result.summary() == summary() else { throw FinanceError.corrupt }
        _ = try result.currentClaims()
        for id in (result.scheduleRequests ?? [:]).keys { _ = try result.scheduleReview(id) }
        for id in (result.budgetRequests ?? [:]).keys { _ = try result.currentBudget(id) }
        return result
    }
}

extension Journal {
    // Keep invalidated references visible until explicitly detached. A replacement
    // or deletion of the transaction cannot silently inherit an old attachment.
    var originalLinks: [String: [String: OriginalLink]] {
        var result = [String: [String: OriginalLink]]()
        for operation in history.values {
            guard let link = operation.command.originalLink,
                  link.revision > (result[link.document]?[link.transaction]?.revision ?? -1) else { continue }
            result[link.document, default: [:]][link.transaction] = link
        }
        return result.mapValues { $0.filter { $0.value.attaching } }.filter { !$0.value.isEmpty && !(unavailableOriginalIDs ?? []).contains($0.key) }
    }

    func originalChange(_ document: String, transaction: String, attaching: Bool) throws -> OriginalLink {
        guard UUID(uuidString: document)?.uuidString.lowercased() == document else { throw FinanceError.invalid }
        let existing = originalLinks[document]?[transaction]
        let head: String
        if attaching {
            guard let current = heads[transaction], existing?.head != current,
                  ledger.transactions.contains(where: { $0.id == transaction }) else { throw FinanceError.stale }
            head = current
        } else {
            guard let existing else { throw FinanceError.stale }
            head = existing.head
        }
        return OriginalLink(document: document, transaction: transaction, head: head,
                            revision: history.count, attaching: attaching)
    }
}
