import Foundation
import CryptoKit

enum AccountLedgerReconciliation {
    static func validDate(_ value: String) -> Bool {
        let f = DateFormatter(); f.calendar = Calendar(identifier: .gregorian); f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = TimeZone(secondsFromGMT: 0); f.dateFormat = "yyyy-MM-dd"; f.isLenient = false
        guard value.count == 10, let date = f.date(from: value) else { return false }; return f.string(from: date) == value
    }
    static func preview(book: [String: ConnorJSONValue], accounts: [[String: ConnorJSONValue]], transactions: [[String: ConnorJSONValue]], conflicts: [[String: ConnorJSONValue]], accountID: String, date: String, observed: String) throws -> [String: ConnorJSONValue] {
        func text(_ v: [String: ConnorJSONValue], _ k: String) -> String { AccountLedgerContract.text(v,k) }
        guard validDate(date) else { throw AccountLedgerError.invalid("核对日期无效。") }
        let actual = try AccountLedgerContract.minor(observed); let bookID = text(book,"id")
        guard let a = accounts.first(where: { text($0,"id") == accountID && text($0,"bookId") == bookID }), ["asset","liability"].contains(text(a,"accountType")), accountID != bookID + "_receivable", a["archived"] != .bool(true) else { throw AccountLedgerError.invalid("请选择未归档的资金账户。") }
        guard text(a,"openingDate").isEmpty || date >= text(a,"openingDate") else { throw AccountLedgerError.invalid("核对日期早于账户开通日期。") }
        let pending = try AccountLedgerProjection.pending(book: bookID,accounts: accounts,transactions: transactions,conflicts: conflicts)
        let pendingAccounts = try AccountLedgerProjection.pendingAccounts(book: bookID,accounts: accounts,transactions: transactions,conflicts: conflicts)
        let blocked = pendingAccounts.contains(accountID) || conflicts.contains { text($0,"collection") == "finance_books" || text($0,"collection") == "finance_accounts" && text($0,"id") == accountID }
        var movement = Decimal.zero; var count = 0; let inactive = AccountLedgerCSVWithdrawalAdmission.inactive(conflicts)
        for tx in transactions where text(tx,"businessDate") <= date {
            let entries = try AccountLedgerBusinessRules.entries(tx).filter { text($0,"accountId") == accountID }; if entries.isEmpty { continue }
            if pending.contains(text(tx,"id")) { if !inactive.contains(text(tx,"id")) { count += 1 }; continue }; if tx["voided"] == .bool(true) { continue }
            for e in entries { movement += try AccountLedgerContract.minor(text(e,"amountMinor")) }
        }
        let comparable = a["openingKnown"] == .bool(true) && count == 0 && !blocked; let difference = actual - movement
        var stamp = ["book:" + bookID + ":" + text(book,"revisionId")]
        stamp += accounts.map { "account:" + text($0,"id") + ":" + text($0,"revisionId") }
        stamp += transactions.map { "transaction:" + text($0,"id") + ":" + text($0,"revisionId") }
        for c in conflicts where ["finance_books","finance_accounts","finance_transactions"].contains(text(c,"collection")) {
            guard case .number(let version)? = c["version"], let exact = Int64(exactly: version) else { throw AccountLedgerError.invalid("冲突版本无效。") }
            stamp.append("conflict:" + text(c,"collection") + ":" + text(c,"id") + ":" + String(exact) + AccountLedgerCSVWithdrawalAdmission.factSuffix(c))
        }
        let input = (["reconciliation-v1",bookID,accountID,date,observed] + stamp.sorted()).joined(separator: "\n")
        let basis = SHA256.hash(data: Data(input.utf8)).map { String(format: "%02x",$0) }.joined()
        func money(_ n: Decimal) -> ConnorJSONValue { .string(NSDecimalNumber(decimal: n).stringValue) }
        return ["kind": .string("reconciliation"),"bookId": .string(bookID),"accountId": .string(accountID),"businessDate": .string(date),"observedMinor": .string(observed),"movementMinor": money(movement),"ledgerMinor": comparable ? money(movement) : .null,"differenceMinor": comparable ? money(difference) : .null,"status": .string(blocked || count > 0 ? "pending" : comparable ? (difference == 0 ? "matched" : "difference") : "opening_unknown"),"pendingTransactionCount": .number(Double(count)),"basis": .string(basis)]
    }
    static func check(_ value: [String: ConnorJSONValue], book: [String: ConnorJSONValue], accounts: [[String: ConnorJSONValue]], transactions: [[String: ConnorJSONValue]], conflicts: [[String: ConnorJSONValue]]) throws {
        let preview = try preview(book: book,accounts: accounts,transactions: transactions,conflicts: conflicts,accountID: AccountLedgerContract.text(value,"accountId"),date: AccountLedgerContract.text(value,"businessDate"),observed: AccountLedgerContract.text(value,"observedMinor"))
        guard preview.allSatisfy({ value[$0.key] == $0.value }) else { throw AccountLedgerError.invalid("账务或核对内容已变化，请重新预览。") }
    }
}

extension AccountLedgerService {
    public func reconciliationPreview(bookID: String, accountID: String, date: String, observedMinor: String) throws -> [String: ConnorJSONValue] {
        return try store.inContext { try store.transaction {
            guard let book = try store.get(collection: "finance_books",id: bookID) else { throw AccountLedgerError.invalid("找不到账本。") }
            return try AccountLedgerReconciliation.preview(book: book,accounts: store.list(collection: "finance_accounts",bookID: bookID),transactions: store.list(collection: "finance_transactions",bookID: bookID),conflicts: store.projectionConflicts(bookID: bookID),accountID: accountID,date: date,observed: observedMinor)

        } }
    }
    @discardableResult public func reconcile(bookID: String, accountID: String, date: String, observedMinor: String, expectedBasis: String, note: String, requestID: String) throws -> [String: ConnorJSONValue] {
        return try store.inContext {
            let suffix = SHA256.hash(data: Data(requestID.utf8)).prefix(12).map { String(format: "%02x",$0) }.joined(); let id = "reconciliation_" + suffix
            if let prior = try store.get(collection: "finance_reports",id: id) {
                let expected = ["bookId": bookID,"accountId": accountID,"businessDate": date,"observedMinor": observedMinor,"basis": expectedBasis,"note": note]
                guard expected.allSatisfy({ AccountLedgerContract.text(prior,$0.key) == $0.value }) else { throw AccountLedgerError.invalid("请求内容已改变。") }; return prior
            }
            var value = try reconciliationPreview(bookID: bookID,accountID: accountID,date: date,observedMinor: observedMinor)
            guard AccountLedgerContract.text(value,"basis") == expectedBasis else { throw AccountLedgerError.invalid("账务或核对内容已变化，请重新预览。") }
            value["schemaVersion"] = .number(2); value["id"] = .string(id); value["revisionId"] = .string("rev_reconciliation_" + suffix); value["note"] = .string(note); value["recordedAt"] = .string(ISO8601DateFormatter().string(from: Date()))
            try store.save(collection: "finance_reports",value: value,requestID: requestID); return value

        }
    }
}
