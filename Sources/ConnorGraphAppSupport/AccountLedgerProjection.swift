import Foundation

enum AccountLedgerProjection {
    private static func text(_ value: [String: ConnorJSONValue],_ key: String) -> String { AccountLedgerContract.text(value,key) }
    static func pendingAccounts(book: String, accounts: [[String: ConnorJSONValue]], transactions: [[String: ConnorJSONValue]], conflicts: [[String: ConnorJSONValue]]) throws -> Set<String> {
        var result = Set<String>(); let txMap = Dictionary(uniqueKeysWithValues: transactions.map { (text($0,"id"),$0) }); let keys = Set(conflicts.filter { $0["admissionOnly"] != .bool(true) }.map { text($0,"collection") + "|" + text($0,"id") })
        let equity = accounts.first { text($0,"id") == book + "_opening" && text($0,"accountType") == "equity" && text($0,"bookId") == book }
        for a in accounts where ["asset","liability"].contains(text(a,"accountType")) {
            let id = text(a,"id"); let opening = text(a,"openingTransactionId")
            if !AccountLedgerAdjustment.selected(a,accounts: accounts,transactions: transactions,conflicts: conflicts).ready || keys.contains("finance_books|" + book) || keys.contains("finance_accounts|" + id) { result.insert(id); continue }
            if try hasMissingOpening(a,equity: equity,opening: txMap[opening],blocked: keys.contains("finance_accounts|" + book + "_opening") || keys.contains("finance_transactions|" + opening)) { result.insert(id) }
        }
        return result
    }
    private static func hasMissingOpening(_ a: [String: ConnorJSONValue], equity: [String: ConnorJSONValue]?, opening: [String: ConnorJSONValue]?, blocked: Bool) throws -> Bool {
        guard try AccountLedgerBusinessRules.hasOpening(a) else { return false }
        guard equity != nil, !blocked, let opening else { return true }; return try !AccountLedgerBusinessRules.openingMatches(a,opening)
    }
    /// Exclusions are built once, so a disputed refund group has no partial effect.
    static func pending(book: String, accounts: [[String: ConnorJSONValue]], transactions: [[String: ConnorJSONValue]], conflicts: [[String: ConnorJSONValue]]) throws -> Set<String> {
        var pending = Set<String>()
        let map = Dictionary(uniqueKeysWithValues: accounts.map { (text($0,"id"),$0) }); let txMap = Dictionary(uniqueKeysWithValues: transactions.map { (text($0,"id"),$0) })
        let keys = Set(conflicts.filter { $0["admissionOnly"] != .bool(true) }.map { text($0,"collection") + "|" + text($0,"id") }); let wholeBook = keys.contains("finance_books|" + book)
        let pendingAccounts = try pendingAccounts(book: book,accounts: accounts,transactions: transactions,conflicts: conflicts)
        var adopted = Set<String>(); let admittedRevisions = AccountLedgerCSVWithdrawalAdmission.admittedRevisionKeys(conflicts)
        for a in accounts where ["asset","liability"].contains(text(a,"accountType")) { let chain = AccountLedgerAdjustment.selected(a,accounts: accounts,transactions: transactions,conflicts: conflicts); if chain.ready { adopted.formUnion(chain.adopted) } }
        for tx in transactions {
            let id = text(tx,"id"); if wholeBook || keys.contains("finance_transactions|" + id) { pending.insert(id); continue }; if tx["voided"] == .bool(true) { continue }
            if text(tx,"kind") == "adjustment", !adopted.contains(id) { pending.insert(id); continue }
            for entry in try AccountLedgerBusinessRules.entries(tx) {
                let accountID = text(entry,"accountId")
                guard let account = map[accountID], !pendingAccounts.contains(accountID), text(account,"bookId") == book, !keys.contains("finance_accounts|" + accountID) else { pending.insert(id); break }
                let allowed: Bool
                if AccountLedgerCSVWithdrawal.isReversal(tx), admittedRevisions.contains(id + "|" + text(tx,"revisionId")) { allowed = true }
                else { allowed = try AccountLedgerBusinessRules.entryAllowed(kind: text(tx,"kind"),type: text(account,"accountType"),positive: AccountLedgerContract.minor(text(entry,"amountMinor")) > 0,account: accountID,book: book) }
                let opened = text(account,"openingDate")
                if !allowed || (!opened.isEmpty && text(tx,"businessDate") < opened) { pending.insert(id); break }
            }
            if text(tx,"kind") == "opening" {
                let funding = try AccountLedgerBusinessRules.entries(tx).filter { text($0,"accountId") != book + "_opening" }
                if funding.count != 1 { pending.insert(id) }
                else if let a = map[text(funding[0],"accountId")] { if try !AccountLedgerBusinessRules.openingMatches(a,tx) { pending.insert(id) } }
                else { pending.insert(id) }
            }
        }
        let groups = Dictionary(grouping: transactions.filter { text($0,"kind") == "refund" && $0["voided"] != .bool(true) },by: { text($0,"originalTransactionId") })
        for (originalID,rows) in groups {
            let original = txMap[originalID]; var invalid = original == nil || original?["voided"] == .bool(true) || original.map { text($0,"kind") } != "expense"
            if let original, !invalid {
                var categories = Set<String>(); for e in try AccountLedgerBusinessRules.entries(original) { if try AccountLedgerContract.minor(text(e,"amountMinor")) > 0 { categories.insert(text(e,"accountId")) } }
                let basis = try AccountLedgerBusinessRules.basis(original); var refunded = Decimal.zero
                for tx in rows {
                    refunded += try AccountLedgerBusinessRules.positive(tx)
                    if text(tx,"originalRevisionId").isEmpty || text(tx,"originalBasis") != basis || text(tx,"businessDate") < text(original,"businessDate") { invalid = true }
                    for e in try AccountLedgerBusinessRules.entries(tx) { if try AccountLedgerContract.minor(text(e,"amountMinor")) < 0, !categories.contains(text(e,"accountId")) { invalid = true } }
                }
                if try refunded > AccountLedgerBusinessRules.positive(original) { invalid = true }
            }
            if invalid || pending.contains(originalID) || rows.contains(where: { pending.contains(text($0,"id")) }) {
                if original != nil { pending.insert(originalID) }; pending.formUnion(rows.map { text($0,"id") })
            }
        }
        return pending
    }
}
