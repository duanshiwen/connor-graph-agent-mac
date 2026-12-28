import Foundation

/// Saved initial decisions and current target versions are distinct; full admission ignores pagination.
enum AccountLedgerCSVBatchView {
    typealias Record = [String: ConnorJSONValue]
    private static func text(_ v: Record?, _ key: String) -> String { AccountLedgerContract.text(v ?? [:],key) }
    private static func object(_ v: Record, _ key: String) -> Record? { if case let .object(o)? = v[key] { return o }; return nil }
    static func preview(book: Record, root: Record, accounts: [Record], transactions: [Record], batches: [Record], sources: [Record], conflicts: [Record], offset: Int, limit: Int) throws -> Record {
        guard (0...100000).contains(offset), (1...200).contains(limit), text(root,"kind") == "csv_commit", text(root,"bookId") == text(book,"id") else { throw AccountLedgerError.invalid("请选择当前账本的正式批次，并使用有效分页。") }
        try AccountLedgerCSVBatch.validate(collection: "finance_batches",value: root); let bookID = text(book,"id"); let id = text(root,"id"); let admission = try AccountLedgerCSVBatch.evaluate(book: bookID,accounts: accounts,transactions: transactions,batches: batches,sources: sources,conflicts: conflicts); let complete = admission.readyBatches.contains(id)
        let rows = sources.filter { text($0,"kind") == "csv_commit_row" && text($0,"batchId") == id }.sorted { (AccountLedgerImportDraft.integer($0,"rowIndex") ?? 0) < (AccountLedgerImportDraft.integer($1,"rowIndex") ?? 0) }; let sourceMap = Dictionary(uniqueKeysWithValues: sources.map { (text($0,"id"),$0) }); let txMap = Dictionary(uniqueKeysWithValues: transactions.map { (text($0,"id"),$0) }); let batchMap = Dictionary(uniqueKeysWithValues: batches.map { (text($0,"id"),$0) })
        func origin(_ member: Record, _ tx: Record?) -> Bool { guard let tx else { return false }; return text(member,"status") == "new" && text(tx,"id") == text(member,"transactionId") && text(tx,"importBatchId") == id && text(tx,"importRowId") == text(member,"id") && text(tx,"importRevisionId") == text(member,"initialRevisionId") }
        let included = complete ? rows.filter { member in let tx = txMap[text(member,"transactionId")]; return origin(member,tx) && tx?["voided"] != .bool(true) }.count : 0
        let page: [ConnorJSONValue] = rows.dropFirst(offset).prefix(limit).map { member in
            let binding = sourceMap[text(member,"bindingId")]; let tx = txMap[text(member,"transactionId")]; let source = sourceMap[text(member,"sourceId")]
            return .object(["member": .object(member),"binding": binding.map(ConnorJSONValue.object) ?? .null,"transaction": tx.map(ConnorJSONValue.object) ?? .null,"sourceVersionAvailable": .bool(text(source,"kind") == "csv_row" && text(source,"revisionId") == text(member,"sourceRevisionId") && source?["startLine"] == member["startLine"]),"originMatches": .bool(origin(member,tx)),"linkedRevisionCurrent": .bool(text(member,"status") == "linked" && tx != nil && text(tx,"revisionId") == text(member,"initialRevisionId"))])
        }
        let total = AccountLedgerImportDraft.integer(root,"rowCount") ?? 0; let draft = batchMap[text(root,"draftId")]; let review = batchMap[text(root,"reviewId")]
        return ["state": .string("committed_batch"),"bookId": .string(bookID),"currency": .string(text(book,"currency")),"batch": .object(root),"complete": .bool(complete),"receivedRowCount": .number(Double(rows.count)),"missingRowCount": .number(Double(max(0,total - rows.count))),"totalRowCount": .number(Double(total)),"createdTransactionCount": object(root,"counts")?["new"] ?? .number(0),"includedCreatedTransactionCount": .number(Double(included)),"draftVersionAvailable": .bool(text(draft,"kind") == "csv_draft" && text(draft,"revisionId") == text(root,"draftRevisionId")),"reviewVersionAvailable": .bool(text(review,"kind") == "csv_review" && text(review,"revisionId") == text(root,"reviewRevisionId") && text(review,"reviewDigest") == text(root,"reviewDigest")),"offset": .number(Double(offset)),"limit": .number(Double(limit)),"hasMore": .bool(offset + limit < rows.count),"rows": .array(page)]
    }
}
