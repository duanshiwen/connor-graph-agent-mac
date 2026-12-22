import Foundation

struct PostingSearch: Sendable {
    enum Status: String, CaseIterable, Sendable {
        case all = "全部", active = "有效", revoked = "已撤销"
    }
    var status = Status.all
    var from = "", until = ""
    var account = "", category = ""
    var minimum = "", maximum = ""
    var strongKey = "", originalID = ""
    var text = ""
    var privateMerchant = ""
    var paymentChannel = ""
    var activeLabel = ""
    var descendants = false

    struct Match: Identifiable, Sendable {
        struct Version: Identifiable, Sendable {
            let id: String
            let replacement: Posting?
        }
        let bookID: String
        let posting: Posting
        let debit: Int64
        let versions: [Version]
        var id: String { posting.id }
        var revoked: Bool { versions.last?.replacement == nil }

        func reversal(in journal: Journal) throws -> Mutation {
            guard journal.bookID == bookID, journal.protectedOpenings?.contains(id) != true,
                  !revoked, let head = versions.last?.id, journal.heads[id] == head,
                  journal.ledger.transactions.first(where: { $0.id == id }) == posting else { throw FinanceError.stale }
            return Mutation(requestID: financeID(), bookID: bookID, currency: journal.ledger.currency,
                            changes: [Revision(txID: id, parent: head, replacement: nil)])
        }
    }

    private func bound(_ raw: String, fallback: Int64) throws -> Int64 {
        if raw.isEmpty { return fallback }
        guard let amount = Int64(raw), amount > 0, String(amount) == raw else { throw FinanceError.invalid }
        return amount
    }

    func results(in journal: Journal) throws -> [Match] {
        let low = try bound(minimum, fallback: 1), high = try bound(maximum, fallback: .max)
        guard low <= high, from.isEmpty || validDate(from), until.isEmpty || validDate(until),
              from.isEmpty || until.isEmpty || from < until else { throw FinanceError.invalid }
        var tagged:Set<String>?
        if !activeLabel.isEmpty {
            guard let labels=journal.preferences.labels,
                  let selected=labels.items.first(where:{ !$0.archived && $0.name==activeLabel }) else { return [] }
            tagged=Set(labels.links.filter { $0.label==selected.id && journal.heads[$0.transaction]==$0.version }.map(\.transaction))
        }
        var categories:Set<String>=[category]
        if descendants && !category.isEmpty, let tree=journal.preferences.parents {
            let children=Dictionary(grouping:tree.keys,by:{ tree[$0] ?? "" })
            var queue=[category]
            while let parent=queue.popLast() {
                for child in children[parent] ?? [] where categories.insert(child).inserted { queue.append(child) }
            }
        }
        var chains = [String: [Match.Version]]()
        let ordered = journal.history.values.sorted {
            ($0.sequence ?? 0, $0.time, $0.id) < ($1.sequence ?? 0, $1.time, $1.id)
        }
        for op in ordered {
            for revision in op.command.changes {
                guard revision.parent == chains[revision.txID]?.last?.id else { throw FinanceError.corrupt }
                chains[revision.txID, default: []].append(.init(id: op.id, replacement: revision.replacement))
            }
        }
        var matches = [Match]()
        for (id, versions) in chains {
            guard let head = versions.last, head.id == journal.heads[id],
                  let tx = versions.last(where: { $0.replacement != nil })?.replacement else { throw FinanceError.corrupt }
            let revoked = head.replacement == nil
            guard status == .all || (status == .revoked) == revoked,
                  from.isEmpty || tx.business_date >= from, until.isEmpty || tx.business_date < until,
                  account.isEmpty || tx.entries.contains(where: { $0.account == account }),
                  category.isEmpty || tx.entries.contains(where: { categories.contains($0.account) }),
                  tagged == nil || (!revoked && tagged?.contains(id)==true),
                  strongKey.isEmpty || tx.strong_key == strongKey, originalID.isEmpty || tx.original_tx_id == originalID,
                  paymentChannel.isEmpty || tx.paymentChannel?.utf8.elementsEqual(paymentChannel.utf8) == true,
                  privateMerchant.isEmpty || tx.privateMerchant?.utf8.elementsEqual(privateMerchant.utf8) == true,
                  text.isEmpty || tx.business_date.contains(text) || tx.entries.contains(where: { $0.account.contains(text) })
            else { continue }
            let debit = try checked(tx.entries.reduce(Decimal.zero) { $0 + Decimal(max(0, $1.amount)) })
            if (low...high).contains(debit) {
                matches.append(Match(bookID: journal.bookID, posting: tx, debit: debit, versions: versions))
            }
        }
        return matches.sorted {
            if $0.posting.business_date != $1.posting.business_date {
                return $0.posting.business_date > $1.posting.business_date
            }
            return $0.id.utf8.lexicographicallyPrecedes($1.id.utf8)
        }
    }
}
