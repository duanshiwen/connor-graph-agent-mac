#if FINANCE_ISOLATED_TESTS
import Foundation

struct EntityEntry: Sendable {
    enum Kind: String, CaseIterable, Sendable {
        case setup = "建立基本科目", expense = "支出", income = "收入", transfer = "转账", refund = "退款"
    }
    var kind: Kind = .expense
    var date = "", funding = "", other = "", minor = "", original = ""

    func edit(_ view: EntityStream, journal: Journal) throws -> EntityStream.Edit {
        guard view.waiting.isEmpty, view.conflicts.isEmpty, journal.ledger.timezone == "Asia/Shanghai"
        else { throw FinanceError.stale }
        var rows = [[String]](), dependencies = Set<String>()
        func add(_ type: String, _ fields: [Any]) throws {
            let data = try JSONSerialization.data(withJSONObject: fields)
            rows.append([financeID(),type,"",try PostingDigests.entityCanonical(data)])
        }
        if kind == .setup {
            guard view.values.values.allSatisfy({ $0.kind == "source" }) else { throw FinanceError.duplicate }
            try add("preference",[journal.ledger.currency.rawValue,journal.ledger.timezone])
            try add("account",["bank","asset","银行","open"])
            try add("account",["cash","asset","现金","open"])
            try add("category",["food","expense","餐饮","open"])
            try add("category",["salary","income","工资","open"])
        } else {
            let current = try EntityLedger(view)
            let chart = current.ledger.accounts
            func money(_ code: String) -> Bool { chart[code] == .asset || chart[code] == .liability }
            guard current.ledger.currency == journal.ledger.currency, validDate(date),
                  let value = Int64(minor), value > 0, String(value) == minor, funding != other, money(funding),
                  !current.archived.contains(other), !current.archived.contains(funding),
                  (kind == .refund) == !original.isEmpty else { throw FinanceError.invalid }
            switch kind {
            case .expense,.refund: guard chart[other] == .expense else { throw FinanceError.invalid }
            case .income: guard chart[other] == .income else { throw FinanceError.invalid }
            case .transfer: guard money(other) else { throw FinanceError.invalid }
            case .setup: throw FinanceError.invalid
            }
            for cell in view.values.values {
                if cell.kind == "preference" { dependencies.insert(cell.operation) }
                if cell.kind == "account" || cell.kind == "category" {
                    let fields = try JSONDecoder().decode([String].self, from: Data(cell.value.utf8))
                    if fields.first == funding || fields.first == other { dependencies.insert(cell.operation) }
                }
            }
            let inbound = kind == .income || kind == .refund
            let lines = [[inbound ? funding : other,minor],[inbound ? other : funding,"-"+minor]]
            var fields: [Any] = [date,current.ledger.currency.rawValue,lines]
            if kind == .refund {
                guard let prior = view.values[original],
                      current.ledger.transactions.contains(where: { $0.id == original && $0.original_tx_id == nil })
                else { throw FinanceError.stale }
                fields.append(original)
                dependencies.insert(prior.operation)
            }
            try add("posting",fields)
        }
        rows.sort { $0[0] < $1[0] }
        return EntityStream.Edit(schema_version: "1", rules_version: "1", book_id: journal.bookID,
            op_id: financeID(), command_id: financeID(), kind: "entity.write", affected_ids: rows.map { $0[0] },
            parents: [], dependencies: dependencies.sorted(), body: .init(changes: rows))
    }
}
#endif
