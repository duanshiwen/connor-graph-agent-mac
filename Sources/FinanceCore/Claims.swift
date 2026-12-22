import Foundation

struct ExpenseClaim: Codable, Equatable, Sendable, Identifiable {
    struct Allocation: Codable, Equatable, Sendable {
        let transaction, minor: String
    }
    let id, receivable: String
    var lines, settlements: [Allocation]
    var documents: [String]
    enum Status: String, Codable, Sendable, CaseIterable {
        case draft, submitted, returned
        var label: String {
            switch self {
            case .draft: "草稿"
            case .submitted: "已提交"
            case .returned: "已退回"
            }
        }
    }
    var status: Status? = nil
    var due: String? = nil
}

struct ClaimBalance: Sendable, Equatable {
    let advanced, received, personal, outstanding: Int64
    let missingDocuments: [String]
    let hasDocuments: Bool
    var progress: String {
        if outstanding == 0 { return personal == advanced ? "已转自费" : "已结清" }
        if received > 0 { return "部分到账" }
        return personal > 0 ? "部分转自费" : "待收款"
    }
    var completeDocuments: Bool { hasDocuments && missingDocuments.isEmpty }
}

extension Journal {
    // The availability set comes from verified originals in this local vault.
    // No path or local-availability flag belongs in the claim itself.
    func claimBalances(_ claims: [ExpenseClaim], available: Set<String> = []) throws -> [String: ClaimBalance] {
        let available=available.subtracting(unavailableOriginalIDs ?? [])
        func identifier(_ s: String) -> Bool {
            (1...128).contains(s.utf8.count) && s.utf8.allSatisfy {
                (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
            }
        }
        var transactions = [String: Posting]()
        for tx in ledger.transactions {
            guard transactions.updateValue(tx, forKey: tx.id) == nil else { throw FinanceError.duplicate }
        }
        var balances = [String: ClaimBalance]()
        var used = [String: Decimal]()
        let receivables = Set(claims.map(\.receivable))
        for claim in claims {
            guard claim.due.map({ validDate($0) }) ?? true, identifier(claim.id), balances[claim.id] == nil, !claim.lines.isEmpty,
                  identifier(claim.receivable), ledger.accounts[claim.receivable] == .asset,
                  claim.documents.allSatisfy(identifier), Set(claim.documents).count == claim.documents.count
            else { throw FinanceError.invalid }
            var advanced = Decimal.zero, received = Decimal.zero, personal = Decimal.zero
            var linked = Set<String>()
            for (isAdvance, allocations) in [(true, claim.lines), (false, claim.settlements)] {
                for allocation in allocations {
                    let id = allocation.transaction
                    guard identifier(id), linked.insert(id).inserted,
                          let amount = Int64(allocation.minor), amount > 0, String(amount) == allocation.minor,
                          let tx = transactions[id] else { throw FinanceError.invalid }
                    try tx.validate(ledger.accounts)
                    let dues = tx.entries.filter { $0.account == claim.receivable }
                    let offsets = tx.entries.filter { $0.account != claim.receivable }
                    guard !dues.isEmpty, !offsets.isEmpty, tx.original_tx_id == nil,
                          dues.allSatisfy({ ($0.amount > 0) == isAdvance }),
                          offsets.allSatisfy({ !receivables.contains($0.account) && ($0.amount < 0) == isAdvance })
                    else { throw FinanceError.invalid }
                    let capacity = dues.reduce(Decimal.zero) { $0 + Decimal(isAdvance ? $1.amount : -$1.amount) }
                    used[id, default: 0] += Decimal(amount)
                    guard used[id, default: 0] <= capacity else { throw FinanceError.unbalanced }
                    let kinds = Set(offsets.compactMap { ledger.accounts[$0.account] })
                    if isAdvance && kinds.isSubset(of: [.asset, .liability]) {
                        advanced += Decimal(amount)
                    } else if !isAdvance && kinds == [.asset] {
                        received += Decimal(amount)
                    } else if !isAdvance && kinds == [.expense] {
                        personal += Decimal(amount)
                    } else { throw FinanceError.invalid }
                }
            }
            let remaining = advanced - received - personal
            guard remaining >= 0 else { throw FinanceError.unbalanced }
            balances[claim.id] = try ClaimBalance(advanced: checked(advanced), received: checked(received),
                                                   personal: checked(personal), outstanding: checked(remaining),
                                                   missingDocuments: claim.documents.filter { !available.contains($0) },
                                                   hasDocuments: !claim.documents.isEmpty)
        }
        return balances
    }
}

// The entire allocation set is reviewed as a unit: two claims can consume
// the same transaction and must never validate against separate snapshots.
struct ClaimRevision: Codable, Sendable, Equatable {
    let previous: String?
    let claims: [ExpenseClaim]
    let postingHeads: [String: String]
}

struct ClaimReview: Sendable {
    let balances: [String: ClaimBalance]
    let staleTransactions: Set<String>
}

extension Journal {
    func claimRevision(_ claims: [ExpenseClaim]) throws -> ClaimRevision {
        _ = try claimBalances(claims)
        var basis = [String: String]()
        for claim in claims {
            for link in claim.lines + claim.settlements {
                guard let head = heads[link.transaction] else { throw FinanceError.stale }
                basis[link.transaction] = head
            }
        }
        return ClaimRevision(previous: claimHead, claims: claims, postingHeads: basis)
    }

    func currentClaims(available: Set<String> = []) throws -> ClaimReview {
        guard let revision = claimRevisionID else { return ClaimReview(balances: [:], staleTransactions: []) }
        guard let op = history[revision], op.id == claimHead,
              let saved = op.command.claims else { throw FinanceError.corrupt }
        let stale = Set(saved.postingHeads.compactMap { id, head in heads[id] != head ? id : nil })
        var active = [ExpenseClaim]()
        for var claim in saved.claims {
            // Unconfirmed replacement advances cannot establish the amount
            // due. Exclude the affected claim until a native review.
            if claim.lines.contains(where: { stale.contains($0.transaction) }) { continue }
            claim.settlements.removeAll { stale.contains($0.transaction) }
            active.append(claim)
        }
        return try ClaimReview(balances: claimBalances(active, available: available), staleTransactions: stale)
    }
}
