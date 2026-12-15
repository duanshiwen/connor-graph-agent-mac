import Foundation

struct ExpenseClaim: Codable, Equatable, Sendable, Identifiable {
    struct Allocation: Codable, Equatable, Sendable {
        let transaction, minor: String
    }
    let id, receivable: String
    var lines, settlements: [Allocation]
    var documents: [String]
}

struct ClaimBalance: Sendable, Equatable {
    let advanced, received, personal, outstanding: Int64
    let missingDocuments: [String]
    let hasDocuments: Bool
    var completeDocuments: Bool { hasDocuments && missingDocuments.isEmpty }
}

extension Journal {
    // The availability set comes from verified originals in this local vault.
    // No path or local-availability flag belongs in the claim itself.
    func claimBalances(_ claims: [ExpenseClaim], available: Set<String> = []) throws -> [String: ClaimBalance] {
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
            guard identifier(claim.id), balances[claim.id] == nil, !claim.lines.isEmpty,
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
