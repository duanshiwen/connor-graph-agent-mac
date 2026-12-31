import Foundation

struct SharedLedgerDraft: Sendable,Equatable {
    typealias Record = [String: ConnorJSONValue]
    let id: String
    let meta: Record
    let lines: [Record]
    var lifetime: Int64 = 0

    struct Review: Equatable,Sendable {
        let text: String
        let ids: [String]
    }

    func review(_ service: AccountLedgerService,owner: String,book: String,posted: Bool = false) throws -> Review {
        try service.store.inContext(expected: owner) {
            let store = service.store
            let text = AccountLedgerContract.text
            let invalid = AccountLedgerError.invalid("账本、账户或草案依据已变化，请重新核对。")
            guard let root = try store.get(collection: "finance_books",id: book),
                  case .object(let revisions)? = meta["accounts"],text(meta,"id") == id,text(meta,"book") == book,
                  (1...12).contains(lines.count),meta["count"] == .number(Double(lines.count)) else { throw invalid }
            let ids = lines.indices.map { "tx_"+id+"_"+String($0) }
            for (i,row) in lines.enumerated() {
                guard text(row,"id") == ids[i],text(row,"bookId") == book,text(row,"kind") == "expense" else { throw invalid }
                try AccountLedgerContract.validate(collection: "finance_transactions",value: row)
            }
            if posted { return Review(text: "已确认 \(ids.count) 笔 · 回执 "+String(id.prefix(8)),ids: ids) }
            guard root["archived"] != .bool(true),root["revisionId"] == meta["revision"],
                  try !store.hasPendingLedgerSync(),try store.conflicts(bookID: book).isEmpty else { throw invalid }
            let accounts = try store.list(collection: "finance_accounts",bookID: book)
            let existing = try store.list(collection: "finance_transactions",bookID: book)
            let currency = text(root,"currency")
            var descriptions: [String] = []
            var total = Decimal.zero
            func account(_ entry: Record) throws -> String {
                let key = text(entry,"accountId")
                guard let match = accounts.first(where: { text($0,"id") == key }),
                      match["archived"] != .bool(true),match["revisionId"] == revisions[key] else { throw invalid }
                return text(match,"name")
            }
            for row in lines {
                let key = text(row,"id")
                guard Set(row.keys) == Set(["id","bookId","revisionId","schemaVersion","kind","businessDate","note","entries"]),
                      try store.get(collection: "finance_transactions",id: key) == nil,
                      try store.history(collection: "finance_transactions",id: key).isEmpty,
                      case .array(let entries)? = row["entries"],entries.count == 2,
                      case .object(let category) = entries[0],case .object(let source) = entries[1] else { throw invalid }
                try AccountLedgerBusinessRules.validate(row,accounts: accounts,transactions: existing)
                let amount = text(category,"amountMinor")
                let number = try AccountLedgerContract.minor(amount)
                guard number > 0 else { throw invalid }
                for tx in existing where text(tx,"kind") == "expense" && tx["voided"] != .bool(true) && tx["businessDate"] == row["businessDate"] {
                    if case .array(let values)? = tx["entries"] {
                        for case .object(let e) in values where text(e,"amountMinor") == amount {
                            throw AccountLedgerError.invalid("发现同日同额流水，请取消共享并核对。")
                        }
                    }
                }
                total += number
                let parts = [text(row,"businessDate"),text(row,"note"),try account(source),try account(category),ledgerMoney(amount,currency)+" "+currency]
                descriptions.append(parts.joined(separator: " · "))
            }
            let cost = ledgerMoney(NSDecimalNumber(decimal: total).stringValue,currency)
            return Review(text: text(root,"name")+" · 支出 \(lines.count) 笔 · "+cost+" "+currency+"\n"+descriptions.joined(separator: "\n"),ids: ids)
        }
    }
}
