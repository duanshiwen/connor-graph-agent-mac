#if FINANCE_ISOLATED_TESTS
import Foundation
import CryptoKit

struct EntityEntry: Sendable {
    enum Kind: String, CaseIterable, Sendable {
        case setup = "建立基本科目", expense = "支出", income = "收入", transfer = "转账", refund = "退款"
        case asset = "资产科目", liability = "负债科目", expenseClass = "支出分类", incomeClass = "收入分类"
        case amend = "更正金额", void = "撤销流水"
        case mapping = "来源映射", rule = "商户规则"
        var role: String? {
            switch self {
            case .asset: "asset"
            case .liability: "liability"
            case .expenseClass: "expense"
            case .incomeClass: "income"
            default: nil
            }
        }
        var maintenance: Bool { role != nil || self == .mapping || self == .rule }
    }
    var kind: Kind = .expense
    var date = "", funding = "", other = "", minor = "", original = ""

    var archived = false

    static func identity(_ book: String, _ type: String, _ key: String) throws -> String {
        guard PostingDigests.validID(book), ["preference","account","category","mapping","rule","budget","claim","due","position","saving","repayment","proof","watch","scenario"].contains(type),
              !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              key.utf8.elementsEqual(key.precomposedStringWithCanonicalMapping.utf8),
              key.rangeOfCharacter(from: .controlCharacters) == nil else { throw FinanceError.invalid }
        let text = ["connor-entity-key-v1",book,type,key].joined(separator: "\n")
        var bytes = Array(SHA256.hash(data: Data(text.utf8)).prefix(16))
        bytes[6] = (bytes[6] & 15) | 64
        bytes[8] = (bytes[8] & 63) | 128
        return [0..<4,4..<6,6..<8,8..<10,10..<16].map { range in
            bytes[range].map { String(format: "%02x", $0) }.joined()
        }.joined(separator: "-")
    }

    static func readBudget(_ value: String, id: String, book: String) throws -> BudgetPlan {
        let raw = Data(value.utf8)
        let fields = try JSONDecoder().decode([String].self, from: raw)
        guard (5...124).contains(fields.count), try PostingDigests.entityCanonical(raw) == value,
              fields[0] == "*" || fields[0].range(of: "^[a-z][a-z0-9]{0,31}$", options: .regularExpression) != nil,
              try identity(book, "budget", fields[0]) == id, ["positive","none"].contains(fields[2]),
              let percent = Int(fields[3]), String(percent) == fields[3] else { throw FinanceError.invalid }
        let plan = BudgetPlan(id: id, category: fields[0], from: fields[1]+"-01", limits: Array(fields.dropFirst(4)),
                              carry: fields[2] == "positive", threshold: percent)
        _ = try plan.budget()
        return plan
    }

    static func budgetRef(_ type: String, _ value: String, scope: String) -> Bool {
        if type == "preference" { return true }
        guard scope != "*", type == "category",
              let fields = try? JSONDecoder().decode([String].self, from: Data(value.utf8)) else { return false }
        return fields.count == 4 && fields[0] == scope && fields[1] == "expense" && fields[3] == "open"
    }

    static func budget(_ view: EntityStream, book: String, fields: [String]) throws -> EntityStream.Edit {
        try budget(view,book:book,fields:fields,ledger:EntityLedger(view))
    }

    private static func budget(_ view:EntityStream,book:String,fields:[String],ledger:EntityLedger) throws -> EntityStream.Edit {
        guard let scope = fields.first, !ledger.archived.contains(scope) else { throw FinanceError.invalid }
        let id = try identity(book,"budget",scope)
        let value = try PostingDigests.entityCanonical(JSONEncoder().encode(fields))
        let plan = try readBudget(value, id: id, book: book)
        _ = try plan.rows(in: ledger.ledger)
        let old = view.values[id]
        guard old == nil || (old?.kind == "budget" && old?.value != value) else { throw FinanceError.duplicate }
        let refs = Set(view.values.values.filter { budgetRef($0.kind,$0.value,scope: scope) }.map(\.operation))
        return .init(schema_version: "1", rules_version: "1", book_id: book, op_id: financeID(),
                     command_id: financeID(), kind: "entity.write", affected_ids: [id],
                     parents: old.map { [$0.operation] } ?? [], dependencies: refs.sorted(),
                     body: .init(changes: [[id,"budget",old?.operation ?? "",value]]))
    }

    static func plans(_ text:String) throws -> [[String]] {
        guard text.utf8.count<=180000 else { throw FinanceError.invalid }
        let rows=text.replacingOccurrences(of:"\r\n",with:"\n").trimmingCharacters(in:.whitespacesAndNewlines).components(separatedBy:"\n")
        guard (2...64).contains(rows.count) else { throw FinanceError.invalid }
        return rows.map { $0.components(separatedBy:",").map { $0.trimmingCharacters(in:.whitespaces) } }
    }

    static func rename(_ view:EntityStream,book:String,text:String) throws -> EntityStream.Edit {
        guard text.utf8.count<=64000 else { throw FinanceError.invalid }
        let lines=text.replacingOccurrences(of:"\r\n",with:"\n").trimmingCharacters(in:.whitespacesAndNewlines).components(separatedBy:"\n")
        return try rename(view,book:book,names:lines.map { $0.split(separator:",",maxSplits:1,omittingEmptySubsequences:false).map(String.init) })
    }

    static func rename(_ view:EntityStream,book:String,names:[[String]]) throws -> EntityStream.Edit {
        guard (2...64).contains(names.count),view.conflicts.isEmpty,view.waiting.isEmpty else { throw FinanceError.invalid }
        _=try EntityLedger(view)
        var chart=[String:(String,EntityStream.Cell,[String])]()
        var refs=Set<String>()
        for (id,cell) in view.values {
            if cell.kind=="preference" { refs.insert(cell.operation) }
            guard cell.kind=="account" || cell.kind=="category" else { continue }
            let fields=try JSONDecoder().decode([String].self,from:Data(cell.value.utf8))
            guard fields.count==4 else { throw FinanceError.invalid }
            chart[fields[0]]=(id,cell,fields)
        }
        var rows=[[String]](),ids=Set<String>(),parents=Set<String>()
        for pair in names {
            guard pair.count==2,let (id,cell,old)=chart[pair[0]],ids.insert(id).inserted,
                  view.heads[id]==[cell.operation],old[3]=="open",old[2] != pair[1],
                  !pair[1].trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,
                  pair[1].rangeOfCharacter(from:.controlCharacters)==nil,
                  pair[1].utf8.elementsEqual(pair[1].precomposedStringWithCanonicalMapping.utf8)
            else { throw FinanceError.invalid }
            var fields=old
            fields[2]=pair[1]
            let value=try PostingDigests.entityCanonical(JSONEncoder().encode(fields))
            rows.append([id,cell.kind,cell.operation,value])
            parents.insert(cell.operation)
        }
        return .init(schema_version:"1",rules_version:"1",book_id:book,op_id:financeID(),command_id:financeID(),
                     kind:"entity.write",affected_ids:ids.sorted(),parents:parents.sorted(),
                     dependencies:refs.subtracting(parents).sorted(),body:.init(changes:rows.sorted { $0[0]<$1[0] }))
    }

    static func reviseBudgets(_ view:EntityStream,book:String,plans:[[String]]) throws -> EntityStream.Edit {
        guard (2...64).contains(plans.count) else { throw FinanceError.invalid }
        let ledger=try EntityLedger(view)
        var rows=[[String]](),ids=Set<String>(),parents=Set<String>(),refs=Set<String>()
        for fields in plans {
            let plan=try budget(view,book:book,fields:fields,ledger:ledger)
            let row=plan.body.changes[0]
            guard ids.insert(row[0]).inserted,!row[2].isEmpty,view.heads[row[0]]==[row[2]] else { throw FinanceError.stale }
            rows.append(row)
            parents.insert(row[2])
            refs.formUnion(plan.dependencies)
        }
        rows.sort { $0[0]<$1[0] }
        return .init(schema_version:"1",rules_version:"1",book_id:book,op_id:financeID(),command_id:financeID(),
                     kind:"entity.write",affected_ids:ids.sorted(),parents:parents.sorted(),
                     dependencies:refs.subtracting(parents).sorted(),body:.init(changes:rows))
    }

    static func revisedBudget(_ view:EntityStream,journal:Journal,fields:[String],cancel:String) throws -> EntityStream.Edit {
        let ledger=try EntityLedger(view)
        let plan=try budget(view,book:journal.bookID,fields:fields,ledger:ledger)
        if cancel.isEmpty { return plan }
        let postings=Dictionary(uniqueKeysWithValues:ledger.ledger.transactions.map { ($0.id,$0) })
        let ids=cancel.components(separatedBy:",")
        guard (1...63).contains(ids.count),Set(ids).count==ids.count,
              ledger.ledger.currency==journal.ledger.currency,
              let scope=fields.first,let row=plan.body.changes.first,!row[2].isEmpty,
              view.heads[row[0]]==[row[2]] else { throw FinanceError.invalid }
        var rows=plan.body.changes
        var parents=Set(plan.parents)
        let refunded=Set(ledger.ledger.transactions.compactMap { $0.original_tx_id })
        for id in ids {
            guard let tx=postings[id],
                  let cell=view.values[id],cell.kind=="posting",view.heads[id]==[cell.operation],
                  !refunded.contains(id),tx.original_tx_id==nil,tx.entries.count>=2,
                  let last=tx.entries.last,last.amount<0,
                  tx.entries.dropLast().allSatisfy({ $0.amount>0 && ledger.ledger.accounts[$0.account] == .expense }),
                  scope=="*" || tx.entries.dropLast().contains(where:{ $0.account==scope }),
                  tx.entries.allSatisfy({ !ledger.archived.contains($0.account) })
            else { throw FinanceError.invalid }
            rows.append([id,"posting",cell.operation,#"["void"]"#])
            parents.insert(cell.operation)
        }
        rows.sort { $0[0]<$1[0] }
        return .init(schema_version:"1",rules_version:"1",book_id:journal.bookID,op_id:financeID(),command_id:financeID(),
                     kind:"entity.write",affected_ids:rows.map { $0[0] },parents:parents.sorted(),
                     dependencies:Set(plan.dependencies).subtracting(parents).sorted(),body:.init(changes:rows))
    }

    static func repayment(_ view:EntityStream,_ f:[String],correcting:Bool=false) throws -> EntityStream.Edit {
        guard f.count==9,validDate(f[0]+"-01"),validDate(f[1]) else { throw FinanceError.invalid }
        let ledger=try EntityLedger(view)
        let accounts=ledger.ledger.accounts
        let bank=f[2],loan=f[3]
        let id=try identity(view.bookID,"repayment",loan+"/"+f[0])
        guard accounts[bank] == .asset,accounts[loan] == .liability,
              !ledger.archived.contains(bank),!ledger.archived.contains(loan),
              !ledger.receivables.contains(bank),ledger.suspended.isEmpty,
              !ledger.totals.missingOpenings.contains(loan),let debt=ledger.totals.balances[loan] else { throw FinanceError.invalid }
        var codes:Set<String>=[bank,loan]
        func amount(_ text:String) throws -> Int64 {
            guard let n=Int64(text),(1...999999999999).contains(n),String(n)==text else { throw FinanceError.invalid }
            return n
        }
        var total=try amount(f[4])
        var parents=[String]()
        var previous:Int64=0
        if correcting {
            guard let item=ledger.ledger.transactions.first(where:{$0.id==id}),
                  let cell=view.values[id],view.heads[id]==[cell.operation],item.original_tx_id==nil,
                  (2...4).contains(item.entries.count),let first=item.entries.first,let last=item.entries.last,
                  first.account==loan,first.amount>0,last.account==bank,last.amount<0,
                  item.entries.dropFirst().dropLast().allSatisfy({ accounts[$0.account] == .expense && $0.amount>0 })
            else { throw FinanceError.invalid }
            previous=first.amount
            parents=[cell.operation]
        } else if view.heads[id] != nil { throw FinanceError.duplicate }
        guard Decimal(debt)<=Decimal(previous)-Decimal(total) else { throw FinanceError.invalid }
        var lines=[[loan,f[4]]]
        for i in [5,7] where f[i+1] != "0" {
            guard accounts[f[i]] == .expense,!ledger.archived.contains(f[i]),codes.insert(f[i]).inserted else { throw FinanceError.invalid }
            total+=try amount(f[i+1])
            lines.append([f[i],f[i+1]])
        }
        lines.append([bank,String(-total)])
        var refs=Set<String>()
        for cell in view.values.values {
            if cell.kind=="preference" { refs.insert(cell.operation) }
            if cell.kind=="account" || cell.kind=="category" {
                let fields=try JSONDecoder().decode([String].self,from:Data(cell.value.utf8))
                if let code=fields.first,codes.contains(code) { refs.insert(cell.operation) }
            }
        }
        let value=try PostingDigests.entityCanonical(JSONSerialization.data(withJSONObject:[f[1],ledger.ledger.currency.rawValue,lines] as [Any]))
        guard view.values[id]?.value != value else { throw FinanceError.duplicate }
        return .init(schema_version:"1",rules_version:"1",book_id:view.bookID,op_id:financeID(),command_id:financeID(),
                     kind:"entity.write",affected_ids:[id],parents:parents,dependencies:correcting ? [] : refs.sorted(),body:.init(changes:[[id,"posting",parents.first ?? "",value]]))
    }

    static func amendTogether(_ changes:[EntityEntry],in view:EntityStream,journal:Journal) throws -> EntityStream.Edit {
        guard (2...64).contains(changes.count),Set(changes.map { $0.original }).count==changes.count else { throw FinanceError.invalid }
        var rows=[[String]](),parents=Set<String>(),dependencies=Set<String>()
        let ledger=try EntityLedger(view)
        for part in changes {
            if part.kind == .void {
                guard part.other.isEmpty,part.minor.isEmpty,
                      let row=ledger.ledger.transactions.first(where:{ $0.id==part.original }),
                      row.original_tx_id == nil,(2...17).contains(row.entries.count),
                      let last=row.entries.last,last.amount<0,
                      row.entries.allSatisfy({ !ledger.archived.contains($0.account) }),
                      row.entries.dropLast().allSatisfy({ $0.amount>0 && ledger.ledger.accounts[$0.account] == .expense })
                else { throw FinanceError.invalid }
            } else {
                guard part.kind == .amend,part.other.contains("=") else { throw FinanceError.invalid }
            }
            let edit=try part.edit(view,journal:journal,verified:ledger)
            rows.append(edit.body.changes[0])
            parents.formUnion(edit.parents)
            dependencies.formUnion(edit.dependencies)
        }
        rows.sort { $0[0]<$1[0] }
        return .init(schema_version:"1",rules_version:"1",book_id:journal.bookID,op_id:financeID(),command_id:financeID(),
                     kind:"entity.write",affected_ids:rows.map { $0[0] },parents:parents.sorted(),
                     dependencies:dependencies.subtracting(parents).sorted(),body:.init(changes:rows))
    }

    private func amend(_ view: EntityStream, journal: Journal,ledger:EntityLedger,grouped:Bool) throws -> EntityStream.Edit {
        guard ledger.ledger.currency == journal.ledger.currency, let cell = view.values[original],
              cell.kind == "posting", view.heads[original] == [cell.operation],
              let item = ledger.ledger.transactions.first(where: { $0.id == original }) else { throw FinanceError.stale }
        var value = #"["void"]"#
        var dependencies = [String]()
        if kind == .void {
            guard minor.isEmpty, !ledger.ledger.transactions.contains(where: { $0.original_tx_id == original })
            else { throw FinanceError.invalid }
        } else if !other.isEmpty {
            let parts = item.entries.dropLast()
            guard (grouped || parts.count>=2),(1...16).contains(parts.count), let funding = item.entries.last, funding.amount < 0,
                  item.original_tx_id == nil, !ledger.ledger.transactions.contains(where: { $0.original_tx_id == original }),
                  Set(parts.map { $0.account }).count == parts.count,
                  parts.allSatisfy({ $0.amount > 0 && ledger.ledger.accounts[$0.account] == .expense && !ledger.archived.contains($0.account) }),
                  other.contains("=") else { throw FinanceError.invalid }
            var categories=other
            if grouped && !other.contains(",") {
                let pair=other.components(separatedBy:"=")
                guard pair.count==2,!pair[0].isEmpty,pair[1]==minor else { throw FinanceError.invalid }
                categories=pair[0]
            }
            let next = try EntityEntry(kind:.expense, date:item.business_date, funding:funding.account,
                                       other:categories, minor:minor).edit(view,journal:journal,verified:ledger)
            value = next.body.changes[0][3]
            guard value != cell.value else { throw FinanceError.duplicate }
            dependencies = next.dependencies.filter { $0 != cell.operation }
        } else {
            guard let amount = Int64(minor), String(amount) == minor, amount > 0,
                  var fields = try JSONSerialization.jsonObject(with: Data(cell.value.utf8)) as? [Any],
                  fields.count >= 3, var lines = fields[2] as? [[String]], lines.count == 2 else { throw FinanceError.invalid }
            if let principal=item.entries.first(where:{ $0.amount>0 && ledger.ledger.accounts[$0.account] == .liability }),
               let debit=item.entries.first(where:{ $0.amount<0 && ledger.ledger.accounts[$0.account] == .asset }) {
                guard !ledger.totals.missingOpenings.contains(principal.account),ledger.suspended.isEmpty,
                      !ledger.receivables.contains(debit.account),amount<=999999999999,
                      Decimal(amount)<=Decimal(principal.amount)-Decimal(ledger.totals.balances[principal.account,default:0])
                else { throw FinanceError.invalid }
            }
            for i in lines.indices {
                guard lines[i].count == 2, !ledger.archived.contains(lines[i][0]) else { throw FinanceError.invalid }
                lines[i][1] = lines[i][1].hasPrefix("-") ? "-" + minor : minor
            }
            fields[2] = lines
            value = try PostingDigests.entityCanonical(JSONSerialization.data(withJSONObject: fields))
            guard value != cell.value else { throw FinanceError.duplicate }
            if let id = item.original_tx_id, let source = view.values[id], source.operation != cell.operation {
                dependencies.append(source.operation)
            }
        }
        return .init(schema_version: "1", rules_version: "1", book_id: journal.bookID, op_id: financeID(),
                     command_id: financeID(), kind: "entity.write", affected_ids: [original], parents: [cell.operation],
                     dependencies: dependencies, body: .init(changes: [[original, "posting", cell.operation, value]]))
    }

    private func change(_ view: EntityStream, journal: Journal) throws -> EntityStream.Edit {
        let ledger = try EntityLedger(view)
        let type: String
        let fields: [String]
        if let role = kind.role {
            type = role == "asset" || role == "liability" ? "account" : "category"
            fields = [funding, role, other, archived ? "archived" : "open"]
            if let existing = ledger.ledger.accounts[funding], existing.rawValue != role { throw FinanceError.invalid }
        } else {
            type = kind == .mapping ? "mapping" : "rule"
            fields = [funding, other]
            guard !archived, ledger.ledger.accounts[other] != nil else { throw FinanceError.invalid }
        }
        guard ledger.ledger.currency == journal.ledger.currency else { throw FinanceError.stale }
        var id = try Self.identity(journal.bookID, type, funding), parent = "", dependencies = Set<String>()
        for (key, cell) in view.values {
            if cell.kind == "preference" { dependencies.insert(cell.operation) }
            guard ["account","category","mapping","rule"].contains(cell.kind) else { continue }
            let prior = try JSONDecoder().decode([String].self, from: Data(cell.value.utf8))
            if kind.role == nil, ["account","category"].contains(cell.kind), prior.first == other {
                dependencies.insert(cell.operation)
            }
            guard cell.kind == type, prior.first == funding else { continue }
            guard fields != prior else { throw FinanceError.duplicate }
            id = key
            parent = cell.operation
        }
        guard !parent.isEmpty || (!archived && view.heads[id] == nil) else { throw FinanceError.invalid }
        dependencies.remove(parent)
        let value = try PostingDigests.entityCanonical(JSONEncoder().encode(fields))
        return .init(schema_version: "1", rules_version: "1", book_id: journal.bookID, op_id: financeID(),
                     command_id: financeID(), kind: "entity.write", affected_ids: [id], parents: parent.isEmpty ? [] : [parent],
                     dependencies: dependencies.sorted(), body: .init(changes: [[id, type, parent, value]]))
    }

    func edit(_ view: EntityStream, journal: Journal) throws -> EntityStream.Edit {
        try edit(view,journal:journal,verified:nil)
    }

    private func edit(_ view:EntityStream,journal:Journal,verified:EntityLedger?) throws -> EntityStream.Edit {
        guard view.waiting.isEmpty, view.conflicts.isEmpty, journal.ledger.timezone == "Asia/Shanghai"
        else { throw FinanceError.stale }
        if kind == .amend || kind == .void { return try amend(view,journal:journal,ledger:verified ?? EntityLedger(view),grouped:verified != nil) }
        if kind.maintenance { return try change(view, journal: journal) }
        var rows = [[String]](), dependencies = Set<String>()
        func add(_ type: String, _ fields: [Any]) throws {
            let data = try JSONSerialization.data(withJSONObject: fields)
            let key = type == "preference" ? "book" : fields.first as? String ?? ""
            let id = type == "posting" ? financeID() : try Self.identity(journal.bookID, type, key)
            guard view.heads[id] == nil else { throw FinanceError.stale }
            rows.append([id,type,"",try PostingDigests.entityCanonical(data)])
        }
        if kind == .setup {
            guard view.values.values.allSatisfy({ $0.kind == "source" }) else { throw FinanceError.duplicate }
            try add("preference",[journal.ledger.currency.rawValue,journal.ledger.timezone])
            try add("account",["bank","asset","银行","open"])
            try add("account",["cash","asset","现金","open"])
            try add("category",["food","expense","餐饮","open"])
            try add("category",["salary","income","工资","open"])
        } else {
            let current = try verified ?? EntityLedger(view)
            let chart = current.ledger.accounts
            func money(_ code: String) -> Bool { chart[code] == .asset || chart[code] == .liability }
            guard current.ledger.currency == journal.ledger.currency, validDate(date),
                  let value = Int64(minor), value > 0, String(value) == minor, funding != other, money(funding),
                  !current.archived.contains(other), !current.archived.contains(funding),
                  (kind == .refund) == !original.isEmpty else { throw FinanceError.invalid }
            var parts = [[String]]()
            switch kind {
            case .expense where other.contains("="):
                guard other.utf8.count <= 1024 else { throw FinanceError.invalid }
                let fields = other.components(separatedBy:",")
                guard (2...16).contains(fields.count) else { throw FinanceError.invalid }
                var remaining = value, used = Set<String>()
                for field in fields {
                    let pair = field.components(separatedBy:"=")
                    guard pair.count == 2, used.insert(pair[0]).inserted,
                          chart[pair[0]] == .expense, !current.archived.contains(pair[0]),
                          let amount = Int64(pair[1]), amount > 0, String(amount) == pair[1],
                          amount <= remaining else { throw FinanceError.invalid }
                    remaining -= amount
                    parts.append(pair)
                }
                guard remaining == 0 else { throw FinanceError.invalid }
                parts.sort { $0[0] < $1[0] }
            case .expense,.refund: guard chart[other] == .expense else { throw FinanceError.invalid }
            case .income: guard chart[other] == .income else { throw FinanceError.invalid }
            case .transfer: guard money(other) else { throw FinanceError.invalid }
            default: throw FinanceError.invalid
            }
            for cell in view.values.values {
                if cell.kind == "preference" { dependencies.insert(cell.operation) }
                if cell.kind == "account" || cell.kind == "category" {
                    let fields = try JSONDecoder().decode([String].self, from: Data(cell.value.utf8))
                    if fields.first == funding || fields.first == other || parts.contains(where: { $0[0] == fields.first }) {
                        dependencies.insert(cell.operation)
                    }
                }
            }
            let inbound = kind == .income || kind == .refund
            let lines = parts.isEmpty ? [[inbound ? funding : other,minor],[inbound ? other : funding,"-"+minor]]
                : parts + [[funding,"-"+minor]]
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
