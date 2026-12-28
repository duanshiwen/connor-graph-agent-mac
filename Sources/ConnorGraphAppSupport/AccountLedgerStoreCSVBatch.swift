import Foundation
extension AccountLedgerStore {
    /// Calculation-only exclusions, separate from real user-resolvable sync conflicts.
    public func projectionConflicts(bookID: String) throws -> [[String: ConnorJSONValue]] {
        try inContext { try transaction {
            var result = try conflicts(bookID: bookID); let transactions = try list(collection: "finance_transactions",bookID: bookID)
            guard transactions.contains(where: { AccountLedgerCSVBatch.isImported($0) }) else { return result }
            let admission = try AccountLedgerCSVBatch.evaluate(book: bookID,accounts: list(collection: "finance_accounts",bookID: bookID),transactions: transactions,batches: list(collection: "finance_batches",bookID: bookID),sources: list(collection: "finance_sources",bookID: bookID),conflicts: result)
            for id in admission.pendingTransactions.sorted() { result.append(["collection": .string("finance_transactions"),"id": .string(id),"version": .number(-1),"dependencyOnly": .bool(true),"reason": .string("import_batch_incomplete")]) }
            return result
        } }
    }
}
