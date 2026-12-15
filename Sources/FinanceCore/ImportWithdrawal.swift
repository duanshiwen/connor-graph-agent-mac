import Foundation

struct ImportWithdrawal: Codable, Equatable, Sendable {
    let batch: String
    let revision: Int
    let review: [String]
}

struct WithdrawalReview: Sendable {
    let batch: String
    let review: [String]
    let command: Mutation?
}

extension Journal {
    var importBatches: [Operation] {
        history.values.filter { $0.command.walletImport != nil }.sorted { ($0.sequence ?? 0) > ($1.sequence ?? 0) }
    }

    func withdrawal(_ batch: String, request: String = financeID()) throws -> WithdrawalReview {
        guard let op = importBatches.first(where: { $0.id == batch }),
              let receipt = op.command.walletImport, (0..<history.count).contains(receipt.revision),
              op.sequence == receipt.revision + 1,
              StatementCSV.Wallet.allCases.contains(where: { $0.version == receipt.version }),
              receipt.mapping.count == 32, receipt.fileHash.utf8.count == 64,
              receipt.added.count == op.command.changes.count,
              Set(receipt.added).count == receipt.added.count, receipt.added.allSatisfy({ $0 >= 2 })
        else { throw FinanceError.denied }
        let active = Dictionary(uniqueKeysWithValues: ledger.transactions.map { ($0.id, $0) })
        let records = bankRecords
        var linked = Set(ledger.transactions.compactMap(\.original_tx_id))
        linked.formUnion(records.values.compactMap(\.target))
        for values in originalLinks.values { linked.formUnion(values.keys) }
        if let revision = claimRevisionID, let claims = history[revision]?.command.claims {
            linked.formUnion(claims.postingHeads.keys)
        }
        for revision in (scheduleRequests ?? [:]).values {
            if let schedule = history[revision]?.command.schedule { linked.formUnion(schedule.postingHeads.keys) }
        }
        var changes = [Revision](), detach = [BankEvidence](), review = [String]()
        for change in op.command.changes {
            let id = change.txID
            guard let tx = active[id] else { continue }
            guard change.parent == nil, change.replacement == tx, heads[id] == batch, !linked.contains(id),
                  tx.strong_key?.utf8.count == 64, tx.original_tx_id == nil, tx.entries.count == 2,
                  ledger.accounts[tx.entries[0].account] == .expense, tx.entries[0].amount > 0,
                  [.asset, .liability].contains(ledger.accounts[tx.entries[1].account])
            else { review.append(id); continue }
            changes.append(Revision(txID: id, parent: batch, replacement: nil))
        }
        let sequences = Dictionary(uniqueKeysWithValues: history.values.map { ($0.id, $0.sequence ?? 0) })
        for source in op.command.bankEvidence ?? [] {
            guard let row = records[source.bank] else { review.append(source.bank); continue }
            guard let target = row.target else {
                if source.target == nil { review.append(source.bank) }
                continue
            }
            guard source == row, source.matches(active[target], in: self), let head = heads[target],
                  let sequence = sequences[head], sequence > 0, sequence <= receipt.revision
            else { review.append(source.bank); continue }
            var removal = source
            removal.target = nil
            removal.revision = history.count
            detach.append(removal)
        }
        let evidence = ImportWithdrawal(batch: batch, revision: history.count, review: review)
        let command = changes.isEmpty && detach.isEmpty ? nil :
            Mutation(requestID: request, bookID: bookID, currency: ledger.currency, changes: changes,
                     bankEvidence: detach.isEmpty ? nil : detach, withdrawal: evidence)
        return WithdrawalReview(batch: batch, review: review, command: command)
    }
}

extension FinanceService {
    func reviewWithdrawal(_ batch: String, revision: Int) throws -> (WithdrawalReview, Preview?) {
        cancel()
        guard canImportWallet() else { throw FinanceError.denied }
        let journal = try snapshot()
        guard journal.history.count == revision else { throw FinanceError.stale }
        let review = try journal.withdrawal(batch)
        return try (review, review.command.map { try prepare($0) })
    }
}
