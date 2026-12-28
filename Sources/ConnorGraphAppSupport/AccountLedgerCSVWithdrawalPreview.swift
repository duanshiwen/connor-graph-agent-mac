import Foundation
import CryptoKit

/// Read-only eligibility. No original, reversal, history or pending sync record is changed.
enum AccountLedgerCSVWithdrawalPreview {
    typealias Record = [String: ConnorJSONValue]
    private static func text(_ v: Record?, _ key: String) -> String { AccountLedgerContract.text(v ?? [:],key) }
    private static func hash(_ fields: [String]) -> String { var h = SHA256(); for s in fields { h.update(data: Data((String(s.utf8.count) + ":").utf8)); h.update(data: Data(s.utf8)) }; return h.finalize().map { String(format: "%02x",$0) }.joined() }
    static func rowKey(book: String, source: Record) -> String { hash(["csv-withdraw-row-v1",book] + ["batchId","id","transactionId","initialRevisionId"].map { text(source,$0) }) }
    static func basis(book: Record, root: Record, accounts: [Record], transactions: [Record], batches: [Record], sources: [Record], conflicts: [Record]) throws -> String {
        let id = text(book,"id"); var fields = ["csv-withdraw-preview-v1",id,text(root,"id"),text(root,"revisionId"),text(root,"manifestDigest")]
        for (collection,records) in [("finance_books",[book]),("finance_accounts",accounts),("finance_transactions",transactions),("finance_batches",batches),("finance_sources",sources)] {
            for record in records.filter({ text($0,"bookId") == id }).sorted(by: { text($0,"id") < text($1,"id") }) { fields += [collection,text(record,"id"),text(record,"revisionId")] }
        }
        for conflict in conflicts { guard AccountLedgerImportDraft.integer(conflict,"version") != nil else { throw AccountLedgerError.invalid("冲突版本无效。") } }
        let ordered = conflicts.sorted { a,b in
            if text(a,"collection") != text(b,"collection") { return text(a,"collection") < text(b,"collection") }
            if text(a,"id") != text(b,"id") { return text(a,"id") < text(b,"id") }
            return (AccountLedgerImportDraft.integer(a,"version") ?? 0) < (AccountLedgerImportDraft.integer(b,"version") ?? 0)
        }
        for conflict in ordered { fields += ["conflict",text(conflict,"collection"),text(conflict,"id"),String(AccountLedgerImportDraft.integer(conflict,"version") ?? 0)] }
        return hash(fields)
    }
    static func preview(book: Record, root: Record, accounts: [Record], transactions: [Record], batches: [Record], sources: [Record], conflicts: [Record], offset: Int, limit: Int) throws -> Record {
        guard (0...100000).contains(offset), (1...200).contains(limit), text(root,"kind") == "csv_commit", text(root,"bookId") == text(book,"id") else { throw AccountLedgerError.invalid("请选择当前账本的正式批次，并使用有效分页。") }
        try AccountLedgerCSVBatch.validate(collection: "finance_batches",value: root)
        let bookID = text(book,"id"); let id = text(root,"id"); let admission = try AccountLedgerCSVBatch.evaluate(book: bookID,accounts: accounts,transactions: transactions,batches: batches,sources: sources,conflicts: conflicts); let complete = admission.readyBatches.contains(id)
        var blocks = Set<String>(); if !complete { blocks.insert("source_batch_incomplete") }; let txMap = Dictionary(uniqueKeysWithValues: transactions.map { (text($0,"id"),$0) }); let sourceIDs = Set(sources.map { text($0,"id") })
        let dependencies = Dictionary(grouping: transactions.filter { $0["voided"] != .bool(true) && !text($0,"originalTransactionId").isEmpty },by: { text($0,"originalTransactionId") }).mapValues { $0.map { text($0,"id") }.sorted() }
        var counts = ["reversed":0,"already_voided":0,"linked":0,"skipped":0,"blocked":0]; var rows: [ConnorJSONValue] = []
        let members = sources.filter { text($0,"kind") == "csv_commit_row" && text($0,"batchId") == id }.sorted { (AccountLedgerImportDraft.integer($0,"rowIndex") ?? 0) < (AccountLedgerImportDraft.integer($1,"rowIndex") ?? 0) }
        for member in members {
            var reasons = Set<String>(); var status = text(member,"status") == "linked" ? "linked" : text(member,"status") == "skip" ? "skipped" : "reversed"; var tx: Record?; var dependentIDs: [String] = []
            if status == "reversed" {
                tx = txMap[text(member,"transactionId")]
                if let current = tx {
                    if current["voided"] == .bool(true) { status = "already_voided" }
                    else {
                        if text(current,"revisionId") != text(member,"initialRevisionId") { reasons.insert("original_edited") }
                        dependentIDs = dependencies[text(member,"transactionId")] ?? []; if !dependentIDs.isEmpty { reasons.insert("active_dependency") }
                        if sourceIDs.contains("withdraw_binding_" + String(rowKey(book: bookID,source: member).prefix(24))) { reasons.insert("withdrawal_identity_reserved") }
                    }
                } else { reasons.insert("original_unavailable") }
                if !reasons.isEmpty { status = "blocked" }
            }
            blocks.formUnion(reasons); counts[status,default: 0] += 1
            rows.append(.object(["member": .object(member),"transaction": tx.map(ConnorJSONValue.object) ?? .null,"status": .string(status),"blockingReasons": .array(reasons.sorted().map(ConnorJSONValue.string)),"dependentTransactionIds": .array(dependentIDs.map(ConnorJSONValue.string))]))
        }
        if counts["reversed"] == 0 { blocks.insert("nothing_to_reverse") }
        return ["state": .string("withdrawal_preview"),"bookId": .string(bookID),"currency": .string(text(book,"currency")),"batch": .object(root),"basis": .string(try basis(book: book,root: root,accounts: accounts,transactions: transactions,batches: batches,sources: sources,conflicts: conflicts)),"complete": .bool(complete),"readyForWithdrawal": .bool(blocks.isEmpty),"counts": .object(counts.mapValues { .number(Double($0)) }),"totalRowCount": root["rowCount"] ?? .number(0),"receivedRowCount": .number(Double(rows.count)),"blockingReasons": .array(blocks.sorted().map(ConnorJSONValue.string)),"offset": .number(Double(offset)),"limit": .number(Double(limit)),"hasMore": .bool(offset + limit < rows.count),"rows": .array(Array(rows.dropFirst(offset).prefix(limit))),"createdReversalCount": .number(0)]
    }
}
