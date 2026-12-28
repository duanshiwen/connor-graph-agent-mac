import Foundation
import CryptoKit
/// Read-only whole-group state eligibility; cancelling can stop an incomplete group.
enum AccountLedgerCSVWithdrawalState {
    typealias Record = [String: ConnorJSONValue]
    private static func text(_ v: Record?, _ key: String) -> String { AccountLedgerContract.text(v ?? [:],key) }
    private static func hash(_ fields: [String]) -> String { var h = SHA256(); for s in fields { h.update(data: Data((String(s.utf8.count) + ":").utf8)); h.update(data: Data(s.utf8)) }; return h.finalize().map { String(format: "%02x",$0) }.joined() }
    static func basis(book: Record, root: Record, accounts: [Record], transactions: [Record], batches: [Record], sources: [Record], conflicts: [Record], active: Bool) throws -> String {
        let id = text(book,"id"); var fields = ["csv-withdraw-state-preview-v1",id,text(root,"id"),text(root,"revisionId"),text(root,"manifestDigest"),active ? "active" : "cancelled"]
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
    static func preview(book: Record, root: Record, accounts: [Record], transactions: [Record], batches: [Record], sources: [Record], conflicts: [Record], active: Bool) throws -> Record {
        guard text(root,"kind") == "csv_withdrawal", text(root,"bookId") == text(book,"id") else { throw AccountLedgerError.invalid("请选择当前账本的撤回批次。") }; try AccountLedgerCSVWithdrawal.validate(collection: "finance_batches",value: root)
        let basis = try self.basis(book: book,root: root,accounts: accounts,transactions: transactions,batches: batches,sources: sources,conflicts: conflicts,active: active); var blocks: [String] = []
        if conflicts.contains(where: { text($0,"collection") == "finance_books" && text($0,"id") == text(book,"id") || text($0,"collection") == "finance_batches" && text($0,"id") == text(root,"id") }) { blocks.append("state_version_conflict") }; if text(root,"state") == (active ? "active" : "cancelled") { blocks.append("already_target_state") }
        let current = try AccountLedgerCSVWithdrawalAdmission.evaluate(book: text(book,"id"),accounts: accounts,transactions: transactions,batches: batches,sources: sources,conflicts: conflicts); var target = false
        if active && blocks.isEmpty { let candidate = try AccountLedgerCSVWithdrawal.buildState(root,active: true,basis: basis,reason: "状态资格预览",requestID: "withdrawal-state-preview"); let updated = batches.map { text($0,"id") == text(root,"id") ? candidate : $0 }; let admission = try AccountLedgerCSVWithdrawalAdmission.evaluate(book: text(book,"id"),accounts: accounts,transactions: transactions,batches: updated,sources: sources,conflicts: conflicts); target = admission.readyBatches.contains(text(root,"id")); if !target { blocks.append("withdrawal_group_incomplete") } }
        return ["state": .string("withdrawal_state_preview"),"bookId": .string(text(book,"id")),"batch": .object(root),"expectedRevisionId": .string(text(root,"revisionId")),"targetActive": .bool(active),"basis": .string(basis),"readyForStateChange": .bool(blocks.isEmpty),"currentlyFinanciallyActive": .bool(current.readyBatches.contains(text(root,"id"))),"targetFinanciallyActive": .bool(target),"blockingReasons": .array(blocks.map(ConnorJSONValue.string)),"createdReversalCount": .number(0)]
    }
}
