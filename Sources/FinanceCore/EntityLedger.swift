#if FINANCE_ISOLATED_TESTS
import Foundation

struct EntityLedger: Sendable {
    let ledger: Ledger
    let totals: Statement
    let names, mappings, rules: [String:String]
    let archived: Set<String>

    private(set) var budgets = [String:[BudgetPlan.Row]]()
    var budgetSummary: String {
        budgets.keys.sorted().flatMap { key in
            budgets[key, default: []].map { row in
                "\(key) · \(row.month) 可用 \(row.available)，已用 \(row.spent)，剩余 \(row.remaining)，贡献 \(row.ids.count) 笔" +
                    (row.hit ? " · 达到阈值" : "")
            }
        }.joined(separator: "\n")
    }
    private(set) var claims = [String:ClaimBalance]()
    private(set) var suspended = Set<String>()
    private(set) var receivables = Set<String>()
    private(set) var claimLinks = [String:[String]]()
    var claimSummary:String {
        let rows = claims.keys.sorted().compactMap { id -> String? in
            guard let item = claims[id] else { return nil }
            return "垫付 \(id) · 金额 \(item.advanced) · 已收 \(item.received) · 待收 \(item.outstanding)"
        }
        return (rows + suspended.sorted().map { "垫付 \($0) · 关联失效，需复核" }).joined(separator:"\n")
    }

    static func link(_ view:EntityStream, advance:String, repayments:[String]?) throws -> EntityStream.Edit {
        let key = try EntityEntry.identity(view.bookID,"claim",advance)
        let heads = view.heads[key] ?? []
        guard heads.count <= 1 else { throw FinanceError.stale }
        var fields = [String](), deps = Set<String>()
        if let repayments {
            let ids = [advance]+repayments.sorted()
            guard ids.count <= 64, Set(ids).count == ids.count else { throw FinanceError.duplicate }
            for tx in ids {
                guard let cell = view.values[tx], cell.kind == "posting",cell.value != #"["void"]"# else { throw FinanceError.invalid }
                fields += [tx,cell.operation]
                deps.insert(cell.operation)
            }
        } else {
            guard heads.count == 1 else { throw FinanceError.stale }
            fields = [advance]
        }
        let value = try PostingDigests.entityCanonical(JSONEncoder().encode(fields))
        guard view.values[key]?.value != value else { throw FinanceError.duplicate }
        let op = financeID()
        var next = view
        next.values[key] = .init(kind:"claim",value:value,operation:op)
        let ledger = try EntityLedger(next)
        guard repayments == nil || ledger.claims[advance] != nil else { throw FinanceError.invalid }
        return .init(schema_version:"1",rules_version:"1",book_id:view.bookID,op_id:op,command_id:financeID(),
                     kind:"entity.write",affected_ids:[key],parents:heads,dependencies:deps.sorted(),
                     body:.init(changes:[[key,"claim",heads.joined(separator:","),value]]))
    }

    let excluded: [String:Int64]

    static func correct(_ view: EntityStream, book: String, id: String, parent: String,
                        minor: String) throws -> EntityStream.Edit {
        let review = try EntityLedger(view, isolatedSubtotal: true)
        guard let old = review.excluded[id], let cell = view.values[id], cell.operation == parent,
              view.heads[id] == [parent], let amount = Int64(minor), String(amount) == minor,
              amount >= 0, amount < old else { throw FinanceError.stale }
        var value = #"["void"]"#
        if amount > 0 {
            guard var row = try JSONSerialization.jsonObject(with: Data(cell.value.utf8)) as? [Any], row.count == 4,
                  var lines = row[2] as? [[String]], lines.count == 2 else { throw FinanceError.corrupt }
            for i in lines.indices {
                guard lines[i].count == 2 else { throw FinanceError.corrupt }
                lines[i][1] = lines[i][1].hasPrefix("-") ? "-"+minor : minor
            }
            row[2] = lines
            value = try PostingDigests.entityCanonical(JSONSerialization.data(withJSONObject: row))
        }
        return EntityStream.Edit(schema_version: "1", rules_version: "1", book_id: book, op_id: financeID(),
            command_id: financeID(), kind: "entity.write", affected_ids: [id], parents: [parent],
            dependencies: [], body: .init(changes: [[id, "posting", parent, value]]))
    }

    init(_ view: EntityStream, isolatedSubtotal: Bool = false, claimUntil:String? = nil) throws {
        guard view.waiting.isEmpty, view.conflicts.isEmpty else { throw FinanceError.stale }
        var accounts = [String:AccountKind](), names = [String:String](), archived = Set<String>()
        var mappings = [String:String](), rules = [String:String]()
        var currency: Currency?
        for cell in view.values.values where cell.kind != "posting" && cell.kind != "source" && cell.kind != "budget" && cell.kind != "claim" {
            let data = Data(cell.value.utf8)
            let fields = try JSONDecoder().decode([String].self, from: data)
            guard fields.count >= 2, try PostingDigests.entityCanonical(data) == cell.value,
                  fields.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                      $0.rangeOfCharacter(from: .controlCharacters) == nil &&
                      $0.utf8.elementsEqual($0.precomposedStringWithCanonicalMapping.utf8) }) else { throw FinanceError.invalid }
            let code = fields[0], value = fields[1]
            switch cell.kind {
            case "account", "category":
                guard fields.count == 4, code.range(of: "^[a-z][a-z0-9]{0,31}$", options: .regularExpression) != nil,
                      let kind = AccountKind(rawValue: value),
                      (cell.kind == "account" ? [AccountKind.asset,.liability] : [AccountKind.income,.expense]).contains(kind),
                      accounts.updateValue(kind, forKey: code) == nil,
                      ["archived","open"].contains(fields[3]) else { throw FinanceError.invalid }
                names[code] = fields[2]
                if fields[3] == "archived" { archived.insert(code) }
            case "mapping":
                guard fields.count == 2, mappings.updateValue(value, forKey: code) == nil else { throw FinanceError.invalid }
            case "rule":
                guard fields.count == 2, rules.updateValue(value, forKey: code) == nil else { throw FinanceError.invalid }
            case "preference":
                guard fields.count == 2, currency == nil, value == "Asia/Shanghai", let unit = Currency(rawValue: code)
                else { throw FinanceError.invalid }
                currency = unit
            default: throw FinanceError.invalid
            }
        }
        guard let currency, !accounts.isEmpty,
              mappings.values.allSatisfy({ !archived.contains($0) && (accounts[$0] == .asset || accounts[$0] == .liability) }),
              rules.values.allSatisfy({ !archived.contains($0) && (accounts[$0] == .income || accounts[$0] == .expense) })
        else { throw FinanceError.invalid }
        var postings = [Posting]()
        for (id, cell) in view.values.sorted(by: { $0.key < $1.key }) where cell.kind == "posting" {
            if cell.value == #"["void"]"# { continue }
            guard let row = try JSONSerialization.jsonObject(with: Data(cell.value.utf8)) as? [Any], (3...4).contains(row.count),
                  let day = row[0] as? String, day < "9999-12-31", row[1] as? String == currency.rawValue,
                  let entries = row[2] as? [[String]] else { throw FinanceError.invalid }
            let lines = try entries.map { line -> Entry in
                guard line.count == 2, let amount = Int64(line[1]) else { throw FinanceError.invalid }
                return try Entry(line[0], amount)
            }
            postings.append(Posting(id: id, business_date: day, entries: lines,
                                    original_tx_id: row.count == 4 ? row[3] as? String : nil))
        }
        let byId = Dictionary(uniqueKeysWithValues: postings.map { ($0.id,$0) })
        var blocked = [String:Int64]()
        for (id, group) in Dictionary(grouping: postings.filter { $0.original_tx_id != nil }, by: { $0.original_tx_id ?? "" }) {
            guard let original = byId[id], original.original_tx_id == nil, original.entries.count == 2,
                  let expense = original.entries.first(where: { accounts[$0.account] == .expense }), expense.amount > 0,
                  let funding = original.entries.first(where: { accounts[$0.account] == .asset || accounts[$0.account] == .liability })
            else { throw FinanceError.invalid }
            var amounts = [String:Int64]()
            for refund in group {
                guard refund.business_date >= original.business_date, refund.entries.count == 2,
                      refund.entries.contains(where: { $0.account == expense.account }),
                      let credit = refund.entries.first(where: { $0.account == funding.account }), credit.amount > 0
                else { throw FinanceError.invalid }
                amounts[refund.id] = credit.amount
            }
            if amounts.values.reduce(Decimal.zero, { $0 + Decimal($1) }) > Decimal(expense.amount) {
                blocked.merge(amounts) { old,_ in old }
            }
        }
        guard isolatedSubtotal || blocked.isEmpty else { throw FinanceError.stale }
        excluded = blocked
        postings.removeAll { blocked[$0.id] != nil }
        ledger = Ledger(currency: currency, timezone: "Asia/Shanghai", accounts: accounts, transactions: postings)
        totals = try ledger.statement(from: "0001-01-01", until: "9999-12-31", liquid: [])
        self.names = names
        self.rules = rules
        self.mappings = mappings
        self.archived = archived
        var rows = try view.values.values.filter { $0.kind == "claim" }.map {
            try JSONDecoder().decode([String].self,from:Data($0.value.utf8))
        }.filter { $0.count > 1 }
        if let until = claimUntil {
            rows = rows.compactMap { fields -> [String]? in
                if let p = byId[fields[0]], p.business_date >= until { return nil }
                var relevant = [String]()
                for i in stride(from:0,to:fields.count,by:2) {
                    if let p = byId[fields[i]], p.business_date >= until { continue }
                    relevant += [fields[i], fields[i+1]]
                }
                return relevant
            }
        }
        if !rows.isEmpty {
            var journal = Journal(currency:currency,timezone:"Asia/Shanghai",accounts:accounts,liquid:[],bookID:view.bookID)
            journal.ledger = ledger
            var used = Set<String>(), shared = Set<String>()
            for row in rows {
                for i in stride(from:0,to:row.count,by:2) where !used.insert(row[i]).inserted { shared.insert(row[i]) }
            }
            for row in rows {
                let id = row[0]
                do {
                    guard let advance = byId[id], let due = advance.entries.first(where:{ $0.amount > 0 }) else { throw FinanceError.invalid }
                    var amounts = [ExpenseClaim.Allocation]()
                    for i in stride(from:0,to:row.count,by:2) {
                        let tx = row[i]
                        guard !shared.contains(tx),let p = byId[tx], p.original_tx_id == nil,
                              p.entries.count == 2, p.entries.allSatisfy({ accounts[$0.account] == .asset }),
                              p.business_date >= advance.business_date, let credit = p.entries.first(where:{ $0.amount > 0 }),
                              view.values[tx]?.operation == (view.aliases[row[i+1]] ?? row[i+1]) else { throw FinanceError.invalid }
                        amounts.append(.init(transaction:tx,minor:String(credit.amount)))
                    }
                    let claim = ExpenseClaim(id:id,receivable:due.account,lines:[amounts[0]],settlements:Array(amounts.dropFirst()),documents:[])
                    claims[id] = try journal.claimBalances([claim])[id]
                    receivables.insert(due.account)
                    claimLinks[id] = amounts.map { $0.transaction }
                } catch { suspended.insert(id) }
            }
        }
        if blocked.isEmpty {
            for (id, cell) in view.values where cell.kind == "budget" {
                let plan = try EntityEntry.readBudget(cell.value, id: id, book: view.bookID)
                guard !archived.contains(plan.category), budgets[plan.category] == nil else { throw FinanceError.invalid }
                budgets[plan.category] = try plan.rows(in: ledger)
            }
        }
    }
}
#endif
