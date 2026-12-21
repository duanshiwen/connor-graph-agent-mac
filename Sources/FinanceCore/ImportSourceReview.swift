#if FINANCE_ISOLATED_TESTS
import CryptoKit
import Foundation

// Review verified expense creations only. No mutation or approval is produced.
struct ImportSourceReview: Equatable, Sendable {
    struct Member: Codable, Equatable, Sendable {
        let operation, transaction, day, expense, funding: String
        let amount: Int64
    }
    struct Group: Equatable, Sendable {
        let source: String
        let representative: Member?
        let aliases, disputed: [Member]
    }
    let groups: [Group]
    let total: Int64

    static func resolve(_ source: String, members: [Member]) throws -> Group {
        let sorted = members.sorted { $0.operation < $1.operation }
        guard let first = sorted.first, Set(sorted.map(\.operation)).count == sorted.count else {
            throw FinanceError.corrupt
        }
        let equivalent = sorted.allSatisfy {
            $0.day == first.day && $0.expense == first.expense && $0.funding == first.funding && $0.amount == first.amount
        }
        return equivalent
            ? Group(source: source, representative: first, aliases: Array(sorted.dropFirst()), disputed: [])
            : Group(source: source, representative: nil, aliases: [], disputed: sorted)
    }

    static func compare(_ deliveries: [[FinanceRecord]], seed: Journal, session: FinanceSession,
                        keys: [String: SymmetricKey]) throws -> Self {
        try session.authorized {}
        let scope = session.scope
        var batches = [String: [FinanceRecord]](), sources = [String: [Member]]()
        var operations = Set<String>(), commands = Set<String>(), transactions = Set<String>()
        for delivery in deliveries {
            try Task.checkCancellation()
            try session.authorized {}
            guard (2...101).contains(delivery.count) else { throw FinanceError.invalid }
            var projection = try ImportBatchProjection(seed: seed)
            var header: ImportBatchEvent.Header?
            let records = delivery.sorted { $0.recordId < $1.recordId }
            for record in records {
                guard let key = keys[record.envelope.keyVersion] else { throw FinanceError.denied }
                var raw = try record.open(owner: scope.owner, epoch: scope.epoch, key: key)
                defer { raw.resetBytes(in: raw.indices) }
                let event = try ImportBatchEvent(raw)
                if let header, header != event.header { throw FinanceError.corrupt }
                header = event.header
                if case .commit(_, nil) = event.payload { throw FinanceError.invalid }
                _ = try projection.consume(event, recordID: record.recordId)
            }
            guard let h = header, projection.status(h.batch) == .committed else { throw FinanceError.stale }
            if let previous = batches[h.batch] {
                guard previous == records else { throw FinanceError.corrupt }
                continue
            }
            batches[h.batch] = records
            guard operations.insert(h.operation).inserted, commands.insert(h.command).inserted else {
                throw FinanceError.duplicate
            }
            for row in projection.journal.ledger.transactions {
                guard let source = row.strong_key, transactions.insert(row.id).inserted else { throw FinanceError.duplicate }
                let item = Member(operation: h.operation, transaction: row.id, day: row.business_date,
                                  expense: row.entries[0].account, funding: row.entries[1].account,
                                  amount: row.entries[0].amount)
                sources[source, default: []].append(item)
            }
        }
        var groups = [Group](), total: Int64 = 0
        for source in sources.keys.sorted() {
            let group = try resolve(source, members: sources[source] ?? [])
            if let row = group.representative { try ImportBatchEvent.add(row.amount, to: &total) }
            groups.append(group)
        }
        try Task.checkCancellation()
        return try session.authorized { Self(groups: groups, total: total) }
    }
}
extension ImportSourceReview {
    struct Choice: Codable, Equatable, Sendable {
        let id, source: String
        let candidates: [Member]
        let selected: String?
        let parent: String?
    }
    struct Audit: Sendable {
        let review: ImportSourceReview
        let history: [Choice]
        let applied: [String: String]
        let total: Int64

        init(review: ImportSourceReview, history: [Choice]) throws {
            self.review = review
            self.history = history
            var last = [String: Choice](), seen = Set<String>()
            for change in history {
                let before = last[change.source]
                guard seen.insert(change.id).inserted, change.parent == before?.id,
                      (2...2048).contains(change.candidates.count),
                      try ImportSourceReview.resolve(change.source, members: change.candidates).disputed == change.candidates
                else { throw FinanceError.corrupt }
                if let id = change.selected {
                    guard change.candidates.contains(where: { $0.operation == id }) else { throw FinanceError.invalid }
                } else {
                    guard before?.selected != nil, before?.candidates == change.candidates else { throw FinanceError.stale }
                }
                last[change.source] = change
            }
            var amount = review.total, active = [String: String]()
            for group in review.groups where !group.disputed.isEmpty {
                if let decision = last[group.source], decision.candidates == group.disputed,
                   let id = decision.selected, let row = group.disputed.first(where: { $0.operation == id }) {
                    try ImportBatchEvent.add(row.amount, to: &amount)
                    active[group.source] = id
                }
            }
            applied = active
            total = amount
        }

        func adding(_ choice: Choice) throws -> Audit {
            guard review.groups.first(where: { $0.source == choice.source })?.disputed == choice.candidates else {
                throw FinanceError.stale
            }
            return try Audit(review: review, history: history + [choice])
        }
    }
    struct Inputs: Sendable {
        let deliveries: [[FinanceRecord]]
        let keys: [String: SymmetricKey]
        var device: DeviceSlot.Access? = nil
    }
    struct Ticket: Equatable, Sendable {
        let choice: Choice
        let before, after: Int64
        let expires: ContinuousClock.Instant
    }
}
#endif
