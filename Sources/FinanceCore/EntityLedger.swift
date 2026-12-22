#if FINANCE_ISOLATED_TESTS
import Foundation

extension EntityStream {
    // Compare references locally. Historical payloads retain their original operation IDs.
    func sameAssociation(_ id:String,_ candidate:[String]) throws -> Bool {
        guard let previous=values[id] else { return false }
        func normalized(_ input:[String]) -> [String] {
            var fields=input
            func root(_ op:String) -> String { aliases[op] ?? op }
            switch previous.kind {
            case "claim":
                for index in stride(from:1,to:fields.count,by:2) { fields[index]=root(fields[index]) }
            case "saving" where fields.count>=4:
                fields[3]=fields[3].split(separator:",").map { root(String($0)) }.sorted().joined(separator:",")
            case "proof" where fields.count==4, "due" where fields.count==7:
                let index=fields.count-1
                fields[index]=root(fields[index])
            default: break
            }
            return fields
        }
        let original=try JSONDecoder().decode([String].self,from:Data(previous.value.utf8))
        return normalized(original)==normalized(candidate)
    }
}

struct EntityDue: Sendable, Equatable {
    let fields:[String]
    let date,end:String
    let amount:Int64
    var suspended=false
    init(_ book:String,_ id:String,_ value:String) throws {
        let f=try JSONDecoder().decode([String].self,from:Data(value.utf8))
        guard (5...7).contains(f.count), try PostingDigests.entityCanonical(Data(value.utf8))==value,
              (1...32).contains(f[0].utf8.count),f[0].utf8.allSatisfy({ (97...122).contains($0) }),
              validDate(f[1]+"-01"),let y=Int(f[1].prefix(4)),y<9999,let m=Int(f[1].suffix(2)),
              let day=Int(f[2]),String(day)==f[2],let n=Int64(f[3]),n>0,n<=999999999999,String(n)==f[3],
              try EntityEntry.identity(book,"due",f[0]+"/"+f[1])==id else { throw FinanceError.invalid }
        let start=try FinanceAnalysis.dueDate(year:y,month:m,anchor:day)
        end=try FinanceAnalysis.dueDate(year:y+m/12,month:m%12+1,anchor:day)
        switch f[4] {
        case "open","skip": guard f.count==5 else { throw FinanceError.invalid }
        case "paid": guard f.count==7,PostingDigests.validID(f[5]),PostingDigests.validID(f[6]) else { throw FinanceError.invalid }
        case "delay": guard f.count==6,validDate(f[5]),f[5]>start,f[5]<=end else { throw FinanceError.invalid }
        default: throw FinanceError.invalid
        }
        date=f[4]=="delay" ? f[5] : start
        amount=n
        fields=f
    }
    static func revise(_ view:EntityStream,_ fields:[String]) throws -> EntityStream.Edit {
        guard fields.count>=5,view.waiting.isEmpty,view.conflicts.isEmpty else { throw FinanceError.invalid }
        var f=fields
        if f.count==6,f[4]=="paid",let cell=view.values[f[5]] { f.append(cell.operation) }
        let key=try EntityEntry.identity(view.bookID,"due",f[0]+"/"+f[1])
        let value=try PostingDigests.entityCanonical(JSONEncoder().encode(f))
        _=try EntityDue(view.bookID,key,value)
        let parents=view.heads[key] ?? []
        if let old=view.values[key] {
            guard try !view.sameAssociation(key,f),try EntityDue(view.bookID,key,old.value).fields.prefix(4)==f.prefix(4) else { throw FinanceError.invalid }
        } else if f[4] != "open" { throw FinanceError.invalid }
        let op=financeID()
        var next=view
        next.values[key] = .init(kind:"due",value:value,operation:op)
        guard try EntityLedger(next).dues[key]?.suspended==false else { throw FinanceError.invalid }
        return .init(schema_version:"1",rules_version:"1",book_id:view.bookID,op_id:op,command_id:financeID(),
                     kind:"entity.write",affected_ids:[key],parents:parents,dependencies:Array(f.dropFirst(6)),
                     body:.init(changes:[[key,"due",parents.joined(separator:","),value]]))
    }
}

enum EntityWatch {
    static func read(_ book:String,_ id:String,_ raw:String) throws -> WatchSnapshot {
        let bytes=Data(raw.utf8)
        let fields=try JSONDecoder().decode([String].self,from:bytes)
        guard (5...12293).contains(fields.count),(fields.count-5)%3==0,
              try PostingDigests.entityCanonical(bytes)==raw,
              ["on","off"].contains(fields[3]),let unit=Currency(rawValue:fields[2]),
              try EntityEntry.identity(book,"watch",fields[0]+"/"+fields[1])==id else { throw FinanceError.invalid }
        var quotes=[WatchSnapshot.Quote]()
        for i in stride(from:5,to:fields.count,by:3) {
            guard let price=Int64(fields[i+1]),price<=999999999999 else { throw FinanceError.invalid }
            quotes.append(.init(date:fields[i],price_minor:fields[i+1],source:fields[i+2]))
        }
        let result=WatchSnapshot(id:id,instrument:fields[1],market:fields[0],currency:unit,watch:fields[3]=="on",note:fields[4],quotes:quotes)
        try result.validate()
        return result
    }

    static func revise(_ view:EntityStream,_ fields:[String]) throws -> EntityStream.Edit {
        guard fields.count>=5,!view.incompleteImports else { throw FinanceError.invalid }
        _=try EntityLedger(view)
        let id=try EntityEntry.identity(view.bookID,"watch",fields[0]+"/"+fields[1])
        let raw=try PostingDigests.entityCanonical(JSONEncoder().encode(fields))
        let current=try read(view.bookID,id,raw)
        if let old=view.values[id] {
            guard old.kind=="watch",old.value != raw,try read(view.bookID,id,old.value).currency==current.currency else { throw FinanceError.invalid }
        }
        let parents=view.heads[id] ?? []
        return .init(schema_version:"1",rules_version:"1",book_id:view.bookID,op_id:financeID(),command_id:financeID(),
            kind:"entity.write",affected_ids:[id],parents:parents,dependencies:[],
            body:.init(changes:[[id,"watch",parents.joined(separator:","),raw]]))
    }
}

struct EntityLedger: Sendable {
    private(set) var scenarios=[String:CashScenario]()
    private var codes=[String:String]()
    var scenarioSummary:String {
        scenarios.keys.sorted().compactMap { id -> String? in
            guard let s=scenarios[id],let code=codes[id],let forecast=try? s.project() else { return nil }
            let balances=forecast.balances.map(String.init).joined(separator:" / ")
            let shortage=forecast.firstShortfall.map { "第 \($0) 月" } ?? "无"
            return "情景 \(code) · \(s.name) · \(s.currency.rawValue) · 已核对期初 \(s.opening)\n月末 \(balances) · 首次缺口 \(shortage)"
        }.joined(separator:"\n")
    }
    private(set) var watches=[String:WatchSnapshot]()
    var watchSummary:String {
        watches.keys.sorted().compactMap { id in
            guard let item=watches[id] else { return nil }
            var line="\(item.market)/\(item.instrument) · \(item.currency.rawValue) · \(item.watch ? "自选":"仅观察") · \(item.note) · \(item.quotes.count) 条报价"
            if let q=item.quotes.last { line+="\n\(q.date) · \(q.price_minor) · \(q.source)" }
            return line
        }.joined(separator:"\n")
    }
    var positionSummary:String { Self.describePositions(positions) }
    static func describePositions(_ positions:[String:EntityPosition])->String {
        positions.keys.sorted().compactMap { id -> String? in
            guard let item=positions[id] else { return nil }
            let h=item.value
            let f=item.fields
            let prefix="\(f[0]) / \(f[1]) · \(f[2]) · \(f[f.count-6]) · 来源 \(f.last!)"
            if item.suspended { return prefix+" · 暂停复核" }
            var line=prefix+"\n数量 \(h.units)（精度 \(f[3])） · 成本 \(h.cost) · 已实现 \(h.realized) · 股息 \(h.dividends)"
            if let market=h.market,let unrealized=h.unrealized { line+=" · 市值 \(market) · 未实现 \(unrealized)" }
            else { line+=" · 缺少当日报价" }
            return line
        }.joined(separator:"\n")
    }

    private(set) var positions=[String:EntityPosition]()
    private(set) var proofs=[String:EntityProof]()
    var proofSummary:String { proofs.keys.sorted().compactMap { id in proofs[id].map { id+" · "+$0.protectedSummary } }.joined(separator:"\n") }
    private(set) var savings=[String:EntitySaving]()
    var savingSummary:String { savings.keys.sorted().compactMap { savings[$0]?.summary }.joined(separator:"\n") }
    private(set) var dues=[String:EntityDue]()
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
        guard try !view.sameAssociation(key,fields) else { throw FinanceError.duplicate }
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

    static func requireCorrection(_ edit:EntityStream.Edit, in view:EntityStream) throws {
        guard edit.kind=="entity.write",edit.dependencies.isEmpty,edit.body.changes.count==1,
              let row=edit.body.changes.first,row[1]=="posting" else { throw FinanceError.stale }
        var amount="0"
        if row[3] != #"["void"]"# {
            guard let value=try JSONSerialization.jsonObject(with:Data(row[3].utf8)) as? [Any],value.count==4,
                  let lines=value[2] as? [[String]],let first=lines.first,first.count==2 else { throw FinanceError.stale }
            amount=first[1].hasPrefix("-") ? String(first[1].dropFirst()) : first[1]
        }
        let safe=try correct(view,book:view.bookID,id:row[0],parent:row[2],minor:amount)
        guard safe.body.changes==edit.body.changes else { throw FinanceError.stale }
    }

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
        for cell in view.values.values where cell.kind != "posting" && cell.kind != "source" && cell.kind != "budget" && cell.kind != "claim" && cell.kind != "due" && cell.kind != "position" && cell.kind != "saving" && cell.kind != "proof" && cell.kind != "watch" && cell.kind != "scenario" {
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
            guard let original = byId[id], original.original_tx_id == nil, (2...17).contains(original.entries.count),
                  let funding = original.entries.first(where: { accounts[$0.account] == .asset || accounts[$0.account] == .liability }),
                  funding.amount < 0 else { throw FinanceError.invalid }
            var remaining = [String:Decimal]()
            for line in original.entries where line.account != funding.account {
                guard accounts[line.account] == .expense, line.amount > 0, remaining[line.account] == nil
                else { throw FinanceError.invalid }
                remaining[line.account] = Decimal(line.amount)
            }
            guard remaining.count + 1 == original.entries.count else { throw FinanceError.invalid }
            var amounts = [String:Int64]()
            for refund in group {
                guard refund.business_date >= original.business_date, refund.entries.count == 2,
                      let credit = refund.entries.first(where: { $0.account == funding.account }), credit.amount > 0,
                      let debit = refund.entries.first(where: { remaining[$0.account] != nil }), debit.amount == -credit.amount
                else { throw FinanceError.invalid }
                remaining[debit.account, default:0] -= Decimal(credit.amount)
                amounts[refund.id] = credit.amount
            }
            if remaining.values.contains(where: { $0 < 0 }) {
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
        for (id,cell) in view.values where cell.kind=="scenario" {
            let input=try EntityScenario.read(view.bookID,id,cell.value)
            guard input.currency==currency else { throw FinanceError.invalid }
            scenarios[id]=input
            codes[id]=try JSONDecoder().decode([String].self,from:Data(cell.value.utf8)).first
        }
        for (id,cell) in view.values where cell.kind=="watch" {
            watches[id]=try EntityWatch.read(view.bookID,id,cell.value)
        }
        for (id,cell) in view.values where cell.kind=="position" {
            var row=try EntityPosition(view.bookID,id,cell.value)
            let account=row.fields[0]
            row.suspended=archived.contains(account) || accounts[account] != .asset || row.value.key.currency != currency
            positions[id]=row
        }
        var uses=[String:Int]()
        for (id,cell) in view.values where cell.kind=="due" {
            let row=try EntityDue(view.bookID,id,cell.value)
            dues[id]=row
            if row.fields.count==7 { uses[row.fields[5],default:0]+=1 }
        }
        for (id,row) in dues where row.fields.count==7 {
            let f=row.fields
            guard uses[f[5]]==1,let p=byId[f[5]],p.original_tx_id==nil,(2...17).contains(p.entries.count),
                  view.values[f[5]]?.operation == (view.aliases[f[6]] ?? f[6]),
                  p.business_date>=f[1]+"-01",p.business_date<=row.end,
                  p.entries.contains(where:{ accounts[$0.account] == .asset && $0.amount == -row.amount })
            else { dues[id]?.suspended=true; continue }
            let parts=p.entries.filter { accounts[$0.account] == .expense && $0.amount>0 }
            guard parts.count+1==p.entries.count, Set(parts.map { $0.account }).count==parts.count,
                  parts.reduce(Decimal.zero,{ $0 + Decimal($1.amount) })==Decimal(row.amount)
            else { dues[id]?.suspended=true; continue }
        }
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
        for (id,cell) in view.values where cell.kind=="proof" {
            var item=try EntityProof(view.bookID,id,cell.value)
            if let version=item.version {
                let changed=view.values[item.tx]?.operation != (view.aliases[version] ?? version)
                item.stale=changed || !ledger.transactions.contains(where:{$0.id==item.tx})
            }
            proofs[id]=item
        }
        for (id,cell) in view.values where cell.kind=="saving" {
            var item=try EntitySaving(view.bookID,id,cell.value)
            item.suspended=item.reserved>0 && (!blocked.isEmpty || !item.matches(view,self))
            savings[item.fields[0]]=item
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
