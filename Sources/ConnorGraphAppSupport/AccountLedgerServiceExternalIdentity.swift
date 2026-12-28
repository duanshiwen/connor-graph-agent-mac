import Foundation

extension AccountLedgerService {
    public func lookupExternalIdentity(bookID: String, identity: [String: ConnorJSONValue]) throws -> [String: ConnorJSONValue] {
        try store.inContext { try store.transaction {
            typealias Record = [String: ConnorJSONValue]
            func text(_ v: Record?, _ k: String) -> String { AccountLedgerContract.text(v ?? [:],k) }
            guard try store.get(collection: "finance_books",id: bookID) != nil else { throw AccountLedgerError.invalid("找不到账本。") }
            let k = try AccountLedgerExternalIdentity.key(book: bookID,identity: identity); let id = "external_source_" + k.prefix(24); let binding = try store.get(collection: "finance_sources",id: id); let actual = try store.conflicts(bookID: bookID); let txs = try store.list(collection: "finance_transactions",bookID: bookID); let transaction = txs.first { text($0,"id") == text(binding,"transactionId") }; var pending = false; var compensated = false
            if let transaction {
                let accounts = try store.list(collection: "finance_accounts",bookID: bookID); let batches = try store.list(collection: "finance_batches",bookID: bookID); let sources = try store.list(collection: "finance_sources",bookID: bookID)
                let facts = try AccountLedgerCSVWithdrawalAdmission.facts(book: bookID,accounts: accounts,transactions: txs,batches: batches,sources: sources,actual: actual)
                pending = try AccountLedgerProjection.pending(book: bookID,accounts: accounts,transactions: txs,conflicts: actual + facts).contains(text(transaction,"id"))
                let withdrawal = try AccountLedgerCSVWithdrawalAdmission.evaluate(book: bookID,accounts: accounts,transactions: txs,batches: batches,sources: sources,conflicts: actual); compensated = withdrawal.compensatedTransactions.contains(text(transaction,"id"))
            }
            return try AccountLedgerExternalIdentity.lookup(book: bookID,identity: identity,binding: binding,occupied: store.sourceIdentityOccupied(id),transaction: transaction,bookConflict: actual.contains { text($0,"collection") == "finance_books" && text($0,"id") == bookID },identityConflict: actual.contains { text($0,"collection") == "finance_sources" && text($0,"id") == id },transactionPending: pending,compensated: compensated)
        } }
    }
}
