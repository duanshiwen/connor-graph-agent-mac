#if FINANCE_ISOLATED_TESTS
import Foundation

// Only an explicitly selected entity history. No journal, credentials or outbox.
struct EntityArchive {
    let owner,epoch,book:String
    private func header(_ count:Int) throws -> String {
        for value in [owner,epoch] {
            guard let n=UInt64(value), n>0, String(n)==value else { throw FinanceError.invalid }
        }
        guard UUID(uuidString:book)?.uuidString.lowercased()==book,(1...16384).contains(count) else { throw FinanceError.invalid }
        return "CNFE0001\n\(owner)\n\(epoch)\n\(book)\n\(count)\n"
    }
    private func check(_ rows:[Data],imports:[String:Data]) throws {
        guard rows.count+imports.count<=16384 else { throw FinanceError.invalid }
        var ids=Set(imports.keys)
        for raw in rows {
            let edit=try EntityStream.parse(raw,book:book)
            guard ids.insert(edit.op_id).inserted,!imports.isEmpty || !edit.body.changes.contains(where: { $0[1]=="source" }) else { throw FinanceError.invalid }
        }
        let view=try EntityStream.replay(rows,book:book)
        guard view.waiting.isEmpty else { throw FinanceError.invalid }
        if view.conflicts.isEmpty && view.values.values.contains(where:{ $0.kind=="preference" }) { _ = try EntityLedger(view) }
        if !imports.isEmpty {
            let seed=Journal(currency:.CNY,timezone:"Asia/Shanghai",accounts:["bank":.asset,"food":.expense,"salary":.income],liquid:["bank"],bookID:book)
            _=try History(rows:rows,imports:imports).audit(seed)
        }
    }
    struct History {
        var rows:[Data]
        var imports=[String:Data]()
        func audit(_ journal:Journal) throws -> FrozenEntityEvidence.Audit {
            var inputs=rows.map { FrozenEntityEvidence.Audit.Input(record:financeID(),body:$0) }
            for (id,data) in imports.sorted(by: { $0.key<$1.key }) {
                guard PostingDigests.validID(id) else { throw FinanceError.invalid }
                _=try ImportBatchEvent(data)
                inputs.append(.init(record:id,body:data))
            }
            let draft=FrozenEntityEvidence.Audit(inputs:inputs,reviewed:nil,monthCuts:cuts.isEmpty ? nil : cuts)
            if imports.isEmpty { return draft }
            return .init(inputs:inputs,reviewed:try draft.authenticatedSummary(journal),monthCuts:draft.monthCuts)
        }
        var cuts=[String:[[String]]]()
    }
    private func trailer(_ graph:History) throws -> Data {
        if graph.cuts.isEmpty && graph.imports.isEmpty { return Data() }
        let count=graph.cuts.values.reduce(0) { $0+$1.count }
        guard count<=256 else { throw FinanceError.invalid }
        let view=try EntityStream.replay(graph.rows,book:book)
        var result="\(count)\n",remaining=100000
        for key in graph.cuts.keys.sorted() {
            let cuts=graph.cuts[key]!
            guard !cuts.isEmpty,validDate(key+"-01"),key<"9999-01" else { throw FinanceError.invalid }
            for cut in cuts {
                remaining-=cut.count
                guard remaining>=0 else { throw FinanceError.invalid }
                result+=key+"|"+cut.joined(separator:",")+"\n"
            }
            _=try view.months(key,cuts:cuts,book:book)
        }
        if !graph.imports.isEmpty {
            result+=String(graph.imports.count)+"\n"
            for (id,data) in graph.imports.sorted(by:{ $0.key<$1.key }) {
                result+=id+"|"+data.base64EncodedString()+"\n"
            }
        }
        return Data(result.utf8)
    }
    // Build a preview off the active journal. Never replace an existing operation.
    func reconcile(_ archives:[Data],material:String) throws -> [Data] {
        let graph=try reconcileHistory(archives,material:material)
        guard graph.cuts.isEmpty,graph.imports.isEmpty else { throw FinanceError.invalid }
        return graph.rows
    }
    func reconcileHistory(_ archives:[Data],material:String) throws -> History {
        var cuts=[String:[[String]]]()
        var imports=[String:Data]()
        var seen=[String:Data](), result=[Data]()
        var length=0
        for archive in archives {
            let graph=try read(archive,material:material)
            if !graph.imports.isEmpty {
                guard imports.isEmpty || imports==graph.imports else { throw FinanceError.stale }
                imports=graph.imports
            }
            for (key,versions) in graph.cuts {
                let prior=cuts[key] ?? []
                guard prior.starts(with:versions) || versions.starts(with:prior) else { throw FinanceError.stale }
                if versions.count>prior.count { cuts[key]=versions }
            }
            for raw in graph.rows {
                let id=try EntityStream.parse(raw,book:book).op_id
                if let previous=seen[id] {
                    guard previous==raw else { throw FinanceError.corrupt }
                    continue
                }
                length+=4*((raw.count+2)/3)+1
                guard length<=16<<20,seen.count<16384 else { throw FinanceError.invalid }
                seen[id]=raw
                result.append(raw)
            }
        }
        try check(result,imports:imports)
        let graph=History(rows:result,imports:imports,cuts:cuts)
        let tail=try trailer(graph)
        guard try length+header(result.count).utf8.count+tail.count<=16<<20 else { throw FinanceError.invalid }
        return graph
    }
    func seal(_ rows:[Data],material:String) throws -> Data {
        try seal(History(rows:rows),material:material)
    }
    func seal(_ graph:History,material:String) throws -> Data {
        let rows=graph.rows
        var bytes=Data(try header(rows.count).utf8)
        if !graph.imports.isEmpty { bytes[7]=51 } else if !graph.cuts.isEmpty { bytes[7]=50 }
        defer { bytes.resetBytes(in:bytes.indices) }
        for raw in rows {
            guard raw.count<=16<<20,bytes.count+4*((raw.count+2)/3)+1<=16<<20 else { throw FinanceError.invalid }
            bytes.append(raw.base64EncodedData())
            bytes.append(10)
        }
        try check(rows,imports:graph.imports)
        bytes.append(try trailer(graph))
        return try BackupContainer.seal(bytes,material:material)
    }
    func open(_ archive:Data,material:String) throws -> [Data] {
        let graph=try read(archive,material:material)
        guard graph.cuts.isEmpty,graph.imports.isEmpty else { throw FinanceError.invalid }
        return graph.rows
    }
    func read(_ archive:Data,material:String) throws -> History {
        var bytes=try BackupContainer.open(archive,material:material)
        defer { bytes.resetBytes(in:bytes.indices) }
        let lines=bytes.split(separator:10,maxSplits:16647,omittingEmptySubsequences:false)
        guard lines.count>=7,lines.last?.isEmpty==true,lines[4].count<=5,
              let n=Int(String(decoding:lines[4],as:UTF8.self)) else { throw FinanceError.invalid }
        let v2=lines[0].elementsEqual("CNFE0002".utf8)
        var expected=Data(try header(n).utf8)
        let v3=lines[0].elementsEqual("CNFE0003".utf8)
        if v3 { expected[7]=51 } else if v2 { expected[7]=50 }
        guard bytes.starts(with:expected),lines.count>=n+6 else { throw FinanceError.invalid }
        let rows=try lines.dropFirst(5).prefix(n).map { line -> Data in
            guard let raw=Data(base64Encoded:Data(line)),raw.base64EncodedData().elementsEqual(line) else { throw FinanceError.invalid }
            return raw
        }
        var graph=History(rows:rows)
        if v2 || v3 {
            guard let count=Int(String(decoding:lines[5+n],as:UTF8.self)),(0...256).contains(count),
                  count>0 || v3,lines[5+n].elementsEqual(String(count).utf8) else { throw FinanceError.invalid }
            let end=n+6+count
            if v3 {
                let k=lines.count-end-2
                guard k>0,k+n<=16384,lines[end].elementsEqual(String(k).utf8) else { throw FinanceError.invalid }
                for line in lines.dropFirst(end+1).dropLast() {
                    guard line.count>37,line.dropFirst(36).first==124 else { throw FinanceError.invalid }
                    let id=String(decoding:line.prefix(36),as:UTF8.self)
                    let body=Data(line.dropFirst(37))
                    guard PostingDigests.validID(id),graph.imports[id]==nil,let raw=Data(base64Encoded:body),
                          raw.base64EncodedData()==body else { throw FinanceError.invalid }
                    graph.imports[id]=raw
                }
            } else if lines.count != end+1 { throw FinanceError.invalid }
            var remaining=100000,prior=""
            for line in lines.dropFirst(6+n).prefix(count) {
                guard line.count>=44,(line.count-7)%37==0 else { throw FinanceError.invalid }
                remaining-=(line.count-7)/37
                guard remaining>=0 else { throw FinanceError.invalid }
                let parts=String(decoding:line,as:UTF8.self).split(separator:"|",omittingEmptySubsequences:false)
                guard parts.count==2,String(parts[0])>=prior else { throw FinanceError.invalid }
                prior=String(parts[0])
                let ids=parts[1].split(separator:",",omittingEmptySubsequences:false).map(String.init)
                graph.cuts[String(parts[0]),default:[]].append(ids)
            }
            if !v3 { let tail=try trailer(graph); guard bytes.suffix(tail.count)==tail else { throw FinanceError.invalid } }
        } else if lines.count != n+6 { throw FinanceError.invalid }
        try check(rows,imports:graph.imports)
        return graph
    }
}

struct EntityStream: Equatable, Sendable {
    var incompleteImports=false
    struct Edit: Codable, Equatable, Sendable {
        struct Body: Codable, Equatable, Sendable { let changes: [[String]] }
        let schema_version, rules_version, book_id: String
        var op_id: String
        let command_id, kind: String
        let affected_ids, parents, dependencies: [String]
        let body: Body
    }
    struct Cell: Equatable, Sendable { let kind, value, operation: String }
    struct Month: Equatable, Sendable {
        let period: String
        let operations: [String]
        let totals: Statement
        let rows: [String:Cell]
        struct RefundEvidence:Equatable,Sendable {
            let date, id, operation, original, originalOperation, category:String
            let amount:Int64
        }
        let refunds:[RefundEvidence]
        struct Slice:Equatable,Sendable {
            let start,end:String
            let income,expense:Int64
            let categories:[String]
        }
        let daily,weekly,previousDays:[Slice]

        static func previous(_ month:String) throws -> String {
            guard month.utf8.count==7,validDate(month+"-01"),let y=Int(month.prefix(4)),let m=Int(month.suffix(2)),
                  y>1 || m>1 else { throw FinanceError.invalid }
            return String(format:"%04d-%02d",m==1 ? y-1:y,m==1 ? 12:m-1)
        }

        func comparison(_ cutoff:String) throws -> [String] {
            guard validDate(cutoff),cutoff.hasPrefix(period+"-"),let day=Int(cutoff.suffix(2)),
                  daily.indices.contains(day-1),daily[day-1].start==cutoff,!previousDays.isEmpty else { throw FinanceError.invalid }
            let current=daily.prefix(day),prior=previousDays.prefix(day)
            func describe(_ label:String,_ rows:ArraySlice<Slice>) throws -> (String,Decimal,Decimal) {
                guard let first=rows.first,let last=rows.last else { throw FinanceError.invalid }
                let income=rows.reduce(Decimal.zero) { $0+Decimal($1.income) }
                let expense=rows.reduce(Decimal.zero) { $0+Decimal($1.expense) }
                return ("\(label) \(first.start) 至 \(last.end) · 收入 \(income) · 费用 \(expense) · 结余 \(income-expense)",income,expense)
            }
            let a=try describe("本期",current),b=try describe("上期",prior)
            let income=a.1-b.1,expense=a.2-b.2
            var result=["仅含已导入记录 · \(currency.rawValue) 最小单位",a.0,b.0,
                        "本期减上期 · 收入 \(income) · 费用 \(expense) · 结余 \(income-expense)"]
            for item in prior+current where !item.categories.isEmpty {
                result.append(item.start+"\n"+item.categories.joined(separator:"\n"))
            }
            return result
        }
        static func slices(_ trend:TrendSnapshot,weekly:Bool,ledger:Ledger,values:[String:Cell],totals:Statement) throws -> [Slice] {
            let periods=weekly ? trend.weekly:trend.daily
            guard periods.reduce(Decimal.zero,{ $0+Decimal($1.income) })==Decimal(totals.income),
                  periods.reduce(Decimal.zero,{ $0+Decimal($1.expense) })==Decimal(totals.expense)
            else { throw FinanceError.corrupt }
            return try periods.enumerated().map { index,part in
                var sums=[String:Decimal](),evidence=[String:[String]]()
                for tx in part.sources {
                    guard let op=values[tx.id]?.operation else { throw FinanceError.corrupt }
                    for entry in tx.entries {
                        let account=entry.account
                        guard let kind=ledger.accounts[account],kind == .income || kind == .expense else { continue }
                        let value=try checked(kind == .income ? -Decimal(entry.amount):Decimal(entry.amount))
                        sums[account,default:0]+=Decimal(value)
                        evidence[account,default:[]].append("\(tx.business_date) · \(value)\n流水 \(tx.id) · 冻结版本 \(op)")
                    }
                }
                var income=Decimal.zero,expense=Decimal.zero
                for (key,value) in sums where value>0 {
                    if ledger.accounts[key] == .income { income+=value } else { expense+=value }
                }
                let categories=try sums.keys.sorted().map { account -> String in
                    let label=ledger.accounts[account] == .income ? "收入":"费用"
                    let value=try checked(sums[account,default:0])
                    let total=ledger.accounts[account] == .income ? income:expense
                    let ratio=TrendSnapshot.share(Decimal(value),total:total).map { String(format:"同向正净额占比 %d.%02d%%",$0/100,$0%100) } ?? "非正净额不计占比"
                    return "\(account) · \(label) \(value) · \(ratio)\n"+evidence[account,default:[]].joined(separator:"\n")
                }
                let next=index+1<periods.count ? periods[index+1].start:"9999-99-99"
                guard let end=trend.daily.last(where:{ $0.start<next })?.start else { throw FinanceError.corrupt }
                return Slice(start:part.start,end:end,income:part.income,expense:part.expense,categories:categories)
            }
        }
        enum Metric: String, CaseIterable, Sendable {
            case income = "当月收入", expense = "当月费用", surplus = "当月结余", net = "期末净资产", debt = "期末欠款"
        }
        struct Contribution: Equatable, Sendable {
            let id, day, operation: String
            let amount: Int64
        }
        let contributions: [Metric:[Contribution]]
        let unknownDebt:Bool
        func available(_ metric:Metric)->Bool {
            if metric == .net { return totals.missingOpenings.isEmpty }
            return metric != .debt || !unknownDebt
        }
        let receivable: Decimal?
        let claimRows: [String]
        let claimSummary: String
        let positions: String
        let currency:Currency
        let eligible:Set<String>
        let allocations:[String]
        let dues:[String:EntityDue]
        let savings:[String:EntitySaving]
        func trial(_ accounts:String, income:String, expense:String, paid:String, includeDue:Bool=false, includeSaving:Bool=false) throws -> CashScenario.Projection {
            guard accounts.utf8.count <= 4096 else { throw FinanceError.invalid }
            var selected = Set<String>(), opening = Decimal.zero
            for item in accounts.components(separatedBy:",") {
                let pair = item.components(separatedBy:"=")
                guard pair.count == 2, eligible.contains(pair[0]), selected.insert(pair[0]).inserted,
                      let value = Int64(pair[1]), value != .min, String(value) == pair[1],
                      !totals.missingOpenings.contains(pair[0]), totals.balances[pair[0],default:0] == value else { throw FinanceError.stale }
                opening += Decimal(value)
                if includeSaving,let plan=savings[pair[0]],plan.reserved>0 {
                    guard !plan.suspended,plan.verified==value else { throw FinanceError.stale }
                    opening -= Decimal(plan.reserved)
                }
            }
            guard let amount = Int64(income), String(amount) == income, amount >= 0,
                  let spend = Int64(expense), String(spend) == expense, spend >= 0,
                  let reflected = Int64(paid), String(reflected) == paid, (0...spend).contains(reflected)
            else { throw FinanceError.invalid }
            var months = [[CashScenario.Item]]()
            for i in 0..<6 {
                var month = [CashScenario.Item]()
                if amount > 0 { month.append(.init(id:financeID(),kind:.income,amount:income,settled:false)) }
                if i == 0 && reflected > 0 { month.append(.init(id:financeID(),kind:.expense,amount:paid,settled:true)) }
                let unpaid = spend - (i == 0 ? reflected : 0)
                if unpaid > 0 { month.append(.init(id:financeID(),kind:.expense,amount:String(unpaid),settled:false)) }
                months.append(month)
            }
            if includeDue {
                guard let year=Int(period.prefix(4)), let number=Int(period.suffix(2)) else { throw FinanceError.invalid }
                for (id,due) in dues {
                    guard let y=Int(due.date.prefix(4)),let m=Int(due.date.dropFirst(5).prefix(2)) else { throw FinanceError.invalid }
                    let index=(y-year)*12+m-number-1
                    guard months.indices.contains(index) else { continue }
                    guard !due.suspended else { throw FinanceError.stale }
                    if ["open","delay"].contains(due.fields[4]) {
                        months[index].append(.init(id:id,kind:.expense,amount:String(due.amount),settled:false))
                    }
                }
            }
            return try CashScenario(id:financeID(),name:"核对后试算",currency:currency,opening:String(checked(opening)),
                                    verified:true,months:months).project()
        }
        func amount(_ metric: Metric) -> Int64 {
            switch metric {
            case .income: totals.income
            case .expense: totals.expense
            case .surplus: totals.surplus
            case .net: totals.knownAssets
            case .debt: totals.debt
            }
        }
        func changes(from previous: Month?) -> [String] {
            let old = previous?.rows ?? [:]
            return Set(old.keys).union(rows.keys).filter { old[$0] != rows[$0] }.sorted()
        }
    }

    func month(_ period: String) throws -> Month {
        guard period.utf8.count == 7, validDate(period+"-01"),
              let y = Int(period.prefix(4)), let m = Int(period.suffix(2)) else { throw FinanceError.invalid }
        let end = String(format: "%04d-%02d-01", y + (m == 12 ? 1 : 0), m % 12 + 1)
        let projection = try EntityLedger(self,claimUntil:end)
        let ledger = projection.ledger
        let keys = Set(ledger.transactions.filter { $0.business_date >= period+"-01" && $0.business_date < end }.map(\.id))
        var refunds=[Month.RefundEvidence]()
        var evidence = [Month.Metric:[Month.Contribution]]()
        for tx in ledger.transactions where tx.business_date < end {
            guard let op = values[tx.id]?.operation else { throw FinanceError.corrupt }
            var income = Decimal.zero, expense = Decimal.zero, net = Decimal.zero, debt = Decimal.zero
            for line in tx.entries {
                switch ledger.accounts[line.account] {
                case .asset: net += Decimal(line.amount)
                case .liability:
                    net += Decimal(line.amount)
                    debt -= Decimal(line.amount)
                case .expense where keys.contains(tx.id): expense += Decimal(line.amount)
                case .income where keys.contains(tx.id): income -= Decimal(line.amount)
                default: break
                }
            }
            if keys.contains(tx.id),let original=tx.original_tx_id {
                guard let basis=values[original],let line=tx.entries.first(where:{ ledger.accounts[$0.account] == .expense }),
                      expense<0 else { throw FinanceError.corrupt }
                refunds.append(.init(date:tx.business_date,id:tx.id,operation:op,original:original,
                    originalOperation:basis.operation,category:line.account,amount:try checked(-expense)))
            }
            let parts: [Month.Metric:Decimal] = [.income: income, .expense: expense, .surplus: income-expense, .net: net, .debt: debt]
            for (metric, value) in parts where value != 0 {
                evidence[metric, default: []].append(.init(id: tx.id, day: tx.business_date, operation: op, amount: try checked(value)))
            }
        }
        var details = [String]()
        let indexed = Dictionary(uniqueKeysWithValues:ledger.transactions.map { ($0.id,$0) })
        func show(_ ids:[String]) throws {
            for id in ids {
                guard let tx = indexed[id],let op = values[id]?.operation else { throw FinanceError.corrupt }
                let lines = tx.entries.map { "\($0.account) \($0.amount)" }.joined(separator:" / ")
                let source = tx.original_tx_id.map { " · 原流水 "+$0 } ?? ""
                details.append("\(tx.business_date) · \(id) · 版本 \(op) · \(lines)"+source)
            }
        }
        for scope in projection.budgets.keys.sorted() {
            if let row = projection.budgets[scope]?.first(where:{ $0.month == period }) {
                details.append("\(scope) · 可用 \(row.available) · 已用 \(row.spent) · 剩余 \(row.remaining)")
                try show(row.ids)
            }
        }
        let firstClaim = details.count
        for id in projection.claimLinks.keys.sorted() {
            details.append("垫付及回款 "+id)
            try show(projection.claimLinks[id] ?? [])
        }
        let assets = Set(ledger.accounts.filter { $0.value == .asset }.keys)
        let eligible = assets.subtracting(projection.archived).subtracting(projection.receivables)
        let closing=try FinanceAnalysis.dueDate(year:y,month:m,anchor:31)
        var positions=[String:EntityPosition]()
        for (id,item) in projection.positions {
            positions[id]=try item.through(closing,book:bookID,id:id)
        }
        var savings=projection.savings
        for (account,plan) in projection.savings where plan.reserved>0 {
            if ledger.transactions.contains(where:{ tx in
                tx.business_date>=end && tx.entries.contains(where:{ $0.account==account })
            }) { savings[account]?.suspended=true }
        }
        let totals=try ledger.statement(from:period+"-01",until:end,liquid:[])
        let trend=try TrendSnapshot(ledger:ledger,from:period+"-01",until:end)
        var previousDays=[Month.Slice]()
        if period != "0001-01" {
            let start=try Month.previous(period)+"-01"
            let prior=try TrendSnapshot(ledger:ledger,from:start,until:period+"-01")
            let statement=try ledger.statement(from:start,until:period+"-01",liquid:[])
            previousDays=try Month.slices(prior,weekly:false,ledger:ledger,values:values,totals:statement)
        }
        let report = Month(period: period, operations: history.keys.sorted(),
            totals: totals,
            rows: values.filter { keys.contains($0.key) },
            refunds:refunds.sorted { ($0.date,$0.id)<($1.date,$1.id) },
            daily:try Month.slices(trend,weekly:false,ledger:ledger,values:values,totals:totals),
            weekly:try Month.slices(trend,weekly:true,ledger:ledger,values:values,totals:totals),
            previousDays:previousDays,
            contributions: evidence,
            unknownDebt: totals.missingOpenings.contains(where:{ledger.accounts[$0] == .liability}),
            receivable:projection.suspended.isEmpty ? projection.claims.values.reduce(Decimal.zero) { $0+Decimal($1.outstanding) } : nil,
            claimRows:Array(details.dropFirst(firstClaim)),
            claimSummary: projection.claimSummary, positions:EntityLedger.describePositions(positions), currency:ledger.currency,
            eligible:projection.suspended.isEmpty ? eligible : [], allocations:details, dues:projection.dues,savings:savings)
        for metric in Month.Metric.allCases where report.available(metric) {
            let sum = evidence[metric, default: []].reduce(Decimal.zero) { $0 + Decimal($1.amount) }
            guard sum == Decimal(report.amount(metric)) else { throw FinanceError.corrupt }
        }
        return report
    }

    func months(_ period: String, cuts: [[String]], book: String) throws -> [Month] {
        var prior = Set<String>()
        return try cuts.map { ids in
            try Task.checkCancellation()
            guard ids == Set(ids).sorted(), prior.isStrictSubset(of: Set(ids)) else { throw FinanceError.corrupt }
            prior = Set(ids)
            let data = try ids.map { id -> Data in
                guard let edit = history[id] else { throw FinanceError.corrupt }
                return try JSONEncoder().encode(edit)
            }
            return try Self.replay(data, book: book).month(period)
        }
    }

    private(set) var bookID = ""
    private(set) var history = [String:Edit]()
    private(set) var blocked = Set<String>()
    var values = [String:Cell]()
    var heads = [String:[String]]()
    var options = [String:[String:Cell]]()
    var conflicts = Set<String>()
    var waiting = Set<String>()
    var aliases = [String:String]()
    var originalOffers = [String:FinanceRecord]()
    var verifiedImports: ImportSourceReview?

    var deliveryOrigins = [String:String]()

    func choiceDetail(_ id:String, candidate:Cell, restored:Bool=false) -> String {
        let old=values[id]
        let origin=restored ? "备份记录" : deliveryOrigins[candidate.operation] ?? "来源待核对"
        let detail=origin+" · 原值 "+(old?.value ?? "无共同生效版本")+"\n候选 "+candidate.value
        guard let old,candidate.kind=="posting" else { return detail }
        var amounts=[String:Decimal]()
        var currency:String?
        func add(_ text:String,_ sign:Decimal) -> Bool {
            if text == #"["void"]"# { return true }
            guard let body=(try? JSONSerialization.jsonObject(with:Data(text.utf8))) as? [Any],body.count >= 3,
                  let unit=body[1] as? String,currency == nil || currency == unit,
                  let entries=body[2] as? [[String]] else { return false }
            currency=unit
            for part in entries {
                guard part.count==2,let minor=Int64(part[1]) else { return false }
                amounts[part[0],default:0] += sign * Decimal(minor)
            }
            return true
        }
        guard add(old.value,-1),add(candidate.value,1) else { return detail+"\n分录无法直接比较" }
        let lines=amounts.keys.sorted().compactMap { account -> String? in
            guard let amount=amounts[account],amount != 0 else { return nil }
            return account+" "+(amount>0 ? "+":"")+NSDecimalNumber(decimal:amount).stringValue
        }
        if lines.isEmpty { return detail+"\n各科目分录净额不变" }
        return detail+"\n分录差额（借正贷负，"+(currency ?? "")+" 最小单位）"+lines.joined(separator:"、")
    }

    private var components = [String:Set<String>]()
    func linked(_ id: String) -> Set<String> { components[id] ?? [] }

    func requireReviewedChoice(_ edit:Edit) throws {
        guard edit.kind=="entity.resolve",values.values.contains(where:{ $0.kind=="preference" }) else { return }
        let selected=Set(edit.affected_ids)
        guard edit.dependencies.isEmpty,!selected.isDisjoint(with:conflicts),
              let first=edit.affected_ids.first,linked(first)==selected else { throw FinanceError.stale }
        let postings=edit.body.changes.filter { ["posting","budget","account","category"].contains($0[1]) }
        for group in Dictionary(grouping:postings,by:{ $0[2] }).values where group.count>1 {
            guard let ids=heads[group[0][0]],ids.contains(where:{ op in
                group.allSatisfy { options[$0[0]]?[op]?.value==$0[3] }
            }) else { throw FinanceError.stale }
        }
        for row in edit.body.changes {
            // The complete component was checked once above.
            guard selected.contains(row[0]),EntityStream.parents(row)==heads[row[0]] else { throw FinanceError.stale }
            if row[1]=="source" { continue }
            guard options[row[0]]?.values.contains(where:{ $0.kind==row[1] && $0.value==row[3] })==true else { throw FinanceError.stale }
        }
    }

    func combine(_ selected: [String:String], book: String) throws -> Edit {
        guard let first = selected.keys.first, selected.count <= 4096,
              linked(first) == Set(selected.keys) else { throw FinanceError.stale }
        var parents = Set<String>(), changes = [[String]]()
        for key in selected.keys.sorted() {
            guard let op = selected[key], let item = options[key]?[op], let ids = heads[key],
                  ids.contains(op) else { throw FinanceError.stale }
            parents.formUnion(ids)
            changes.append([key,item.kind,ids.joined(separator: ","),item.value])
        }
        let postings=changes.filter { $0[1]=="posting" || $0[1]=="budget" }
        let chartOnly=changes.allSatisfy { ($0[1]=="account" || $0[1]=="category") && $0[3].hasPrefix("[") }
        guard parents.count<=4096,changes.count<=64 || postings.count==changes.count || chartOnly else { throw FinanceError.invalid }
        let linkedRows=changes.filter { ["posting","budget","account","category"].contains($0[1]) }
        for group in Dictionary(grouping:linkedRows,by:{ $0[2] }).values {
            guard Set(group.compactMap { selected[$0[0]] }).count==1 else { throw FinanceError.stale }
        }
        return Edit(schema_version: "1", rules_version: "1", book_id: book, op_id: financeID(),
            command_id: financeID(), kind: "entity.resolve", affected_ids: selected.keys.sorted(),
            parents: parents.sorted(), dependencies: [], body: .init(changes: changes))
    }

    static func parents(_ row: [String]) -> [String] {
        row[2].isEmpty ? [] : row[2].components(separatedBy: ",")
    }

    static func parse(_ raw: Data, book: String) throws -> Edit {
        let canonical = try PostingDigests.entityCanonical(raw)
        let e = try JSONDecoder().decode(Edit.self, from: raw)
        func ids(_ list: [String]) -> Bool {
            list.count <= 4096 && list.allSatisfy(PostingDigests.validID) && Set(list).sorted() == list
        }
        guard try PostingDigests.entityCanonical(JSONEncoder().encode(e)) == canonical,
              e.schema_version == "1", e.rules_version == "1", e.book_id == book,
              [book,e.op_id,e.command_id].allSatisfy(PostingDigests.validID),
              ["entity.write","entity.resolve"].contains(e.kind),
              (1...4096).contains(e.affected_ids.count),
              e.affected_ids.count<=64 || (e.kind=="entity.resolve" && e.dependencies.isEmpty && (e.body.changes.allSatisfy {
                  $0.count==4 && ($0[1]=="posting" || $0[1]=="budget") && !$0[2].isEmpty
              } || e.body.changes.allSatisfy {
                  $0.count==4 && ($0[1]=="account" || $0[1]=="category") && !$0[2].isEmpty && $0[3].hasPrefix("[")
              })), ids(e.affected_ids), ids(e.dependencies), ids(e.parents),
              Set(e.parents).isDisjoint(with: e.dependencies), !e.parents.contains(e.op_id), !e.dependencies.contains(e.op_id),
              e.body.changes.count == e.affected_ids.count else { throw FinanceError.invalid }
        for (index,row) in e.body.changes.enumerated() {
            guard row.count == 4, row[0] == e.affected_ids[index], ids(parents(row)),
                  ["account","category","mapping","rule","preference","posting","source","budget","claim","due","position","saving","proof","watch","scenario"].contains(row[1]),
                  !row[3].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  row[3].utf8.elementsEqual(row[3].precomposedStringWithCanonicalMapping.utf8),
                  row[3].rangeOfCharacter(from: .controlCharacters) == nil else { throw FinanceError.invalid }
            if row[1] == "source" {
                guard e.affected_ids.count == 1, e.dependencies.isEmpty else { throw FinanceError.invalid }
                _ = try SourceRevision(row[3], id: row[0])
            }
            if row[1]=="scenario" {
                guard e.affected_ids.count==1,e.dependencies.isEmpty else { throw FinanceError.invalid }
                _=try EntityScenario.read(book,row[0],row[3])
            }
            if row[1]=="watch" {
                guard e.affected_ids.count==1,e.dependencies.isEmpty else { throw FinanceError.invalid }
                _=try EntityWatch.read(book,row[0],row[3])
            }
            if row[1]=="proof" {
                let proof=try EntityProof(book,row[0],row[3])
                guard e.affected_ids.count==1,proof.version != nil || !e.parents.isEmpty,
                      e.dependencies==(e.kind=="entity.resolve" ? [] : Array(proof.fields.dropFirst(3))) else { throw FinanceError.invalid }
            }
            if row[1]=="saving" {
                let saving=try EntitySaving(book,row[0],row[3])
                guard e.affected_ids.count==1,!e.parents.isEmpty || saving.reserved>0,
                      e.dependencies==(e.kind=="entity.resolve" ? [] : saving.basis) else { throw FinanceError.invalid }
            }
            if row[1]=="position" {
                guard e.affected_ids.count==1,e.kind=="entity.resolve" ? e.dependencies.isEmpty : (1...2).contains(e.dependencies.count)
                else { throw FinanceError.invalid }
                _=try EntityPosition(book,row[0],row[3])
            }
            if row[1] == "due" {
                let due=try EntityDue(book,row[0],row[3])
                let deps=e.kind == "entity.resolve" ? [] : Array(due.fields.dropFirst(6))
                guard e.affected_ids.count==1,!e.parents.isEmpty || due.fields[4]=="open",
                      e.dependencies==deps else { throw FinanceError.invalid }
            }
            if row[1] == "claim" {
                let f = try JSONDecoder().decode([String].self, from:Data(row[3].utf8))
                let tx = stride(from:0,to:f.count,by:2).map { f[$0] }
                let deps = Set(stride(from:1,to:f.count,by:2).map { f[$0] })
                guard e.affected_ids.count == 1, f.allSatisfy(PostingDigests.validID),
                      (f.count == 1 && !e.parents.isEmpty) || ((2...128).contains(f.count) && f.count % 2 == 0),
                      try PostingDigests.entityCanonical(Data(row[3].utf8)) == row[3],
                      try EntityEntry.identity(book,"claim",f[0]) == row[0],
                      Set(tx).count == tx.count, Array(tx.dropFirst()) == tx.dropFirst().sorted(),
                      e.dependencies == (e.kind == "entity.resolve" ? [] : deps.sorted()) else { throw FinanceError.invalid }
            }
            if row[1] == "budget" {
                let removals=e.body.changes.filter {
                    $0.count==4 && $0[1]=="posting" && !$0[2].isEmpty && $0[3] == #"["void"]"#
                }
                let pair=(1...63).contains(removals.count) && !row[2].isEmpty && removals.count+1==e.body.changes.count
                let group=e.kind=="entity.resolve" && e.body.changes.allSatisfy {
                    $0.count==4 && ["budget","posting"].contains($0[1]) && !$0[2].isEmpty
                }
                let plans=e.kind=="entity.write" && e.affected_ids.count>1 && e.body.changes.allSatisfy {
                    $0.count==4 && $0[1]=="budget" && !$0[2].isEmpty
                }
                let maximum=plans ? e.affected_ids.count+1 : 2
                guard e.affected_ids.count == 1 || pair || group || plans,
                      e.kind == "entity.resolve" ? e.dependencies.isEmpty : (1...maximum).contains(e.dependencies.count)
                else { throw FinanceError.invalid }
                _ = try EntityEntry.readBudget(row[3], id: row[0], book: book)
            }
            if row[1] != "posting" { continue }
            if row[3] == #"["void"]"# {
                guard !parents(row).isEmpty else { throw FinanceError.invalid }
                continue
            }
            let data = Data(row[3].utf8)
            guard try PostingDigests.entityCanonical(data) == row[3],
                  let body = try JSONSerialization.jsonObject(with: data) as? [Any], (3...4).contains(body.count),
                  let day = body[0] as? String, validDate(day), let code = body[1] as? String,
                  Currency(rawValue: code) != nil, let lines = body[2] as? [[String]], lines.count >= 2
            else { throw FinanceError.invalid }
            if body.count == 4 {
                guard let original = body[3] as? String, PostingDigests.validID(original), original != row[0],
                      e.affected_ids.count == 1, !parents(row).isEmpty || !e.dependencies.isEmpty
                else { throw FinanceError.invalid }
            }
            var total = Decimal.zero
            for line in lines {
                guard line.count == 2, !line[0].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      let amount = Int64(line[1]), String(amount) == line[1], amount != 0, amount != .min
                else { throw FinanceError.invalid }
                total += Decimal(amount)
            }
            guard total == 0 else { throw FinanceError.invalid }
        }
        guard Set(e.body.changes.flatMap(parents)).sorted() == e.parents,
              e.body.changes.contains(where: { parents($0).count > 1 }) == (e.kind == "entity.resolve")
        else { throw FinanceError.invalid }
        return e
    }

    static func replay(_ packets: [Data], book: String) throws -> Self {
        var all = [String:Edit](), commands = [String:Edit]()
        for raw in packets {
            try Task.checkCancellation()
            let e = try parse(raw, book: book)
            if let old = all[e.op_id], old != e { throw FinanceError.duplicate }
            all[e.op_id] = e
            if var old = commands[e.command_id] {
                let previous = old.op_id
                old.op_id = e.op_id
                guard old == e else { throw FinanceError.duplicate }
                if previous < e.op_id { continue }
            }
            commands[e.command_id] = e
        }
        return try replayCore(all,commands:commands,book:book,checkWide:true)
    }

    private static func replayCore(_ all:[String:Edit],commands:[String:Edit],book:String,checkWide:Bool) throws -> Self {
        var view=Self()
        func root(_ id: String) -> String {
            guard let e = all[id] else { return id }
            return commands[e.command_id]!.op_id
        }
        var ops = [String:Edit](), edges = [String:Set<String>]()
        // Rows follow the strictly increasing IDs checked by parse.
        func lookup(_ op:String,_ entity:String)->[String]? {
            guard let edit=ops[op] else { return nil }
            var low=0,high=edit.affected_ids.count
            while low<high {
                let mid=low+(high-low)/2
                let id=edit.affected_ids[mid]
                if id==entity { return edit.body.changes[mid] }
                if id<entity { low=mid+1 } else { high=mid }
            }
            return nil
        }
        for (id,e) in all {
            if root(id) != id { view.aliases[id] = root(id); continue }
            ops[id] = e
            edges[id] = Set((e.parents + e.dependencies).map(root))
        }
        var children = [String:[String]](), degrees = [String:Int]()
        var graph = [String:[String:[String]]]()
        // Preserve the original binding through edits, voids and conflict decisions.
        var origins = [String:String]()
        var natural = [String:[String]]()
        var sources = [String:String]()
        for (id,refs) in edges {
            degrees[id] = refs.filter { ops[$0] != nil }.count
            for ref in refs { children[ref, default: []].append(id) }
        }
        var queue = degrees.filter { $0.value == 0 }.map(\.key), ordered = [String]()
        func verifyHeads(_ edit:Edit,_ past:Set<String>) throws {
            let ids=Set(edit.affected_ids)
            var versions=[String:Set<String>](),consumed=[String:Set<String>]()
            for op in past {
                guard let source=ops[op] else { throw FinanceError.invalid }
                for field in source.body.changes where ids.contains(field[0]) {
                    versions[field[0],default:[]].insert(op)
                    consumed[field[0],default:[]].formUnion(parents(field).map(root))
                }
            }
            for row in edit.body.changes {
                guard let seen=versions[row[0]],seen.subtracting(consumed[row[0]] ?? [])==[root(row[2])]
                else { throw FinanceError.invalid }
            }
        }
        var linkedHistory=Set<String>()
        while let id = queue.popLast() {
            try Task.checkCancellation()
            ordered.append(id)
            if edges[id]!.contains(where: { ops[$0] == nil || view.waiting.contains($0) }) {
                view.waiting.insert(id)
            } else {
                let operation=ops[id]!
                let renaming=operation.kind=="entity.write" && operation.affected_ids.count>1 && !operation.parents.isEmpty &&
                    operation.body.changes.contains { ($0[1]=="account" || $0[1]=="category") && $0[3].hasPrefix("[") }
                if renaming {
                    guard operation.body.changes.allSatisfy({ ($0[1]=="account" || $0[1]=="category") && $0[3].hasPrefix("[") })
                    else { throw FinanceError.invalid }
                    var past=Set<String>(),todo=Array(edges[id] ?? []),pref=Set<String>()
                    while let next=todo.popLast() {
                        guard past.insert(next).inserted else { continue }
                        todo.append(contentsOf:edges[next] ?? [])
                        if ops[next]!.body.changes.contains(where:{ $0[1]=="preference" }) { pref.insert(next) }
                    }
                    try verifyHeads(operation,past)
                    guard pref.count==1,operation.dependencies.map(root)==pref.subtracting(operation.parents.map(root)).sorted()
                    else { throw FinanceError.invalid }
                }
                for row in operation.body.changes {
                    if ["account","category","mapping","rule","preference"].contains(row[1]) {
                        var binding = [String]()
                        if row[3].trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("[") {
                            let raw = Data(row[3].utf8)
                            let fields = try JSONDecoder().decode([String].self, from: raw)
                            guard fields.count == (["account","category"].contains(row[1]) ? 4 : 2),
                                  try PostingDigests.entityCanonical(raw) == row[3],
                                  fields.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                                    $0.rangeOfCharacter(from: .controlCharacters) == nil &&
                                    $0.utf8.elementsEqual($0.precomposedStringWithCanonicalMapping.utf8) })
                            else { throw FinanceError.invalid }
                            binding = Array(fields.prefix(["mapping","rule"].contains(row[1]) ? 1 : 2))
                        }
                        if let old = natural.updateValue(binding, forKey: row[0]), old != binding { throw FinanceError.invalid }
                    }
                    if row[1] == "source" {
                        let key = try SourceRevision(row[3], id: row[0]).source
                        if let old = sources.updateValue(key, forKey: row[0]), old != key { throw FinanceError.invalid }
                    }
                    let ps = parents(row).map(root)
                    guard Set(ps).count == ps.count else { throw FinanceError.invalid }
                    for p in ps {
                        guard lookup(p,row[0])?[1] == row[1]
                        else { throw FinanceError.invalid }
                    }
                    if renaming {
                        guard ps.count==1,let prior=lookup(ps[0],row[0]),prior[3] != row[3] else { throw FinanceError.invalid }
                        let old=try JSONDecoder().decode([String].self,from:Data(prior[3].utf8))
                        let next=try JSONDecoder().decode([String].self,from:Data(row[3].utf8))
                        guard old.count==4,next.count==4,old[3]=="open",next[3]=="open" else { throw FinanceError.invalid }
                    }
                    if row[1]=="proof" {
                        let proof=try EntityProof(book,row[0],row[3])
                        for parent in ps {
                            let previous=try EntityProof(book,row[0],ops[parent]!.body.changes[0][3])
                            guard previous.fields.prefix(3)==proof.fields.prefix(3) else { throw FinanceError.invalid }
                        }
                        if ops[id]!.kind=="entity.resolve" {
                            guard ps.contains(where:{ ops[$0]?.body.changes.first?[3]==row[3] }) else { throw FinanceError.invalid }
                        } else if let version=proof.version {
                            guard ops[root(version)]?.body.changes.contains(where:{$0[0]==proof.tx && $0[1]=="posting" && $0[3] != #"["void"]"#})==true else { throw FinanceError.invalid }
                        }
                    }
                    if row[1]=="saving" {
                        if ops[id]!.kind=="entity.resolve" {
                            guard ps.contains(where:{ ops[$0]?.body.changes.first?[3]==row[3] }) else { throw FinanceError.invalid }
                        } else {
                            let item=try EntitySaving(book,row[0],row[3])
                            let refs=ops[id]!.dependencies.map(root)
                            guard Set(refs).count==refs.count else { throw FinanceError.invalid }
                            try item.validate(refs.map { ops[$0]! })
                        }
                    }
                    if row[1]=="scenario" {
                        let current=try EntityScenario.read(book,row[0],row[3])
                        let prior=ps.map { ops[$0]!.body.changes[0][3] }
                        if ops[id]!.kind=="entity.resolve" {
                            guard prior.contains(row[3]) else { throw FinanceError.stale }
                        } else {
                            for old in prior {
                                guard old != row[3],try EntityScenario.read(book,row[0],old).currency==current.currency else { throw FinanceError.stale }
                            }
                        }
                    }
                    if row[1]=="watch" {
                        let current=try EntityWatch.read(book,row[0],row[3])
                        let prior=ps.map { ops[$0]!.body.changes[0][3] }
                        if ops[id]!.kind=="entity.resolve" {
                            guard prior.contains(row[3]) else { throw FinanceError.stale }
                        } else {
                            for old in prior {
                                guard old != row[3],try EntityWatch.read(book,row[0],old).currency==current.currency else { throw FinanceError.stale }
                            }
                        }
                    }
                    if row[1]=="position" {
                        if ops[id]!.kind=="entity.resolve" {
                            guard ps.contains(where:{ ops[$0]?.body.changes.first?[3]==row[3] }) else { throw FinanceError.invalid }
                        } else {
                            let item=try EntityPosition(book,row[0],row[3])
                            let dependencies=ops[id]!.dependencies.map(root)
                            guard Set(dependencies).count==dependencies.count else { throw FinanceError.invalid }
                            try item.verify(parents:ps.map { ops[$0]!.body.changes[0][3] },refs:dependencies.map { ops[$0]! })
                        }
                    }
                    if row[1] == "due" {
                        let f=try EntityDue(book,row[0],row[3]).fields
                        if ops[id]!.kind=="entity.resolve" {
                            guard ps.contains(where:{ ops[$0]?.body.changes.first?[3]==row[3] }) else { throw FinanceError.invalid }
                        } else {
                            for parent in ps {
                                guard let raw=ops[parent]?.body.changes.first?[3],
                                      try EntityDue(book,row[0],raw).fields.prefix(4)==f.prefix(4) else { throw FinanceError.invalid }
                            }
                            if f.count==7 {
                                guard ops[root(f[6])]?.body.changes.contains(where:{
                                    $0[0]==f[5] && $0[1]=="posting" && $0[3] != #"["void"]"#
                                }) == true else { throw FinanceError.invalid }
                            }
                        }
                    }
                    if row[1] == "claim" {
                        if ops[id]!.kind == "entity.resolve" {
                            guard ps.contains(where:{ ops[$0]?.body.changes.first?[3] == row[3] }) else { throw FinanceError.invalid }
                        } else {
                            let f = try JSONDecoder().decode([String].self,from:Data(row[3].utf8))
                            for i in stride(from:1,to:f.count,by:2) {
                                guard ops[root(f[i])]?.body.changes.contains(where:{
                                    $0[0] == f[i-1] && $0[1] == "posting" && $0[3] != #"["void"]"#
                                }) == true else { throw FinanceError.invalid }
                            }
                        }
                    }
                    if row[1] == "budget" {
                        let plan = try EntityEntry.readBudget(row[3], id: row[0], book: book)
                        if ops[id]!.kind == "entity.resolve" {
                            guard ps.contains(where: { parent in
                                lookup(parent,row[0])?[3]==row[3]
                            })
                            else { throw FinanceError.invalid }
                        } else if let edit=ops[id],edit.affected_ids.count>1,edit.body.changes.allSatisfy({ $0[1]=="budget" }) {
                            guard ps.count==1,lookup(ps[0],row[0])?[3] != row[3] else { throw FinanceError.invalid }
                            if row[0]==edit.affected_ids[0] {
                                var required=Set<String>(["*"])
                                for line in edit.body.changes {
                                    required.insert(try EntityEntry.readBudget(line[3],id:line[0],book:book).category)
                                }
                                let refs=edit.dependencies.map(root)
                                guard Set(refs).count==refs.count else { throw FinanceError.invalid }
                                var past=Set<String>(), todo=Array(edges[id] ?? [])
                                var spent=[String:Set<String>]()
                                while let next=todo.popLast() {
                                    guard past.insert(next).inserted else { continue }
                                    todo.append(contentsOf:edges[next] ?? [])
                                    for field in ops[next]!.body.changes where field[1]=="category" || field[1]=="preference" {
                                        spent[field[0],default:[]].formUnion(parents(field).map(root))
                                    }
                                }
                                try verifyHeads(edit,past)
                                var tips=[String:String]()
                                for op in past {
                                    for entry in ops[op]!.body.changes where spent[entry[0]]?.contains(op) != true {
                                        if entry[1]=="preference" {
                                            guard tips.updateValue(op,forKey:"*")==nil else { throw FinanceError.invalid }
                                        }
                                        if entry[1]=="category",let fields=try? JSONDecoder().decode([String].self,from:Data(entry[3].utf8)),
                                           fields.count==4,fields[1]=="expense",required.contains(fields[0]) {
                                            guard fields[3]=="open",tips.updateValue(op,forKey:fields[0])==nil else { throw FinanceError.invalid }
                                        }
                                    }
                                }
                                guard Set(tips.keys)==required,Set(tips.values).subtracting(edit.parents.map(root))==Set(refs)
                                else { throw FinanceError.invalid }
                            }
                        } else {
                            for removal in ops[id]!.body.changes where removal[1]=="posting" {
                                guard let entry=ops[root(removal[2])]?.body.changes.first(where:{ $0[0]==removal[0] }),
                                      let parent=ps.first,let old=ops[parent]?.body.changes.first(where:{ $0[0]==row[0] }),
                                      old[3] != row[3],
                                      let prior=try JSONSerialization.jsonObject(with:Data(entry[3].utf8)) as? [Any],
                                      prior.count==3,let items=prior[2] as? [[String]],items.count>=2,
                                      let funding=items.last,funding[1].hasPrefix("-"),
                                      items.dropLast().allSatisfy({ !$0[1].hasPrefix("-") }),
                                      plan.category=="*" || items.dropLast().contains(where:{ $0[0]==plan.category })
                                else { throw FinanceError.invalid }
                            }
                            var types = [String]()
                            for ref in ops[id]!.dependencies.map(root) {
                                let matches = ops[ref]!.body.changes.filter { EntityEntry.budgetRef($0[1],$0[3],scope: plan.category) }
                                guard !matches.isEmpty else { throw FinanceError.invalid }
                                types += matches.map { $0[1] }
                            }
                            let refs = ops[id]!.dependencies.map(root)
                            guard refs.count <= (plan.category == "*" ? 1 : 2), Set(refs).count == refs.count,
                                  Set(types).sorted() == (plan.category == "*" ? ["preference"] : ["category","preference"])
                            else { throw FinanceError.invalid }
                        }
                    }
                    if row[1] == "posting", row[3] != #"["void"]"# {
                        guard let body = try JSONSerialization.jsonObject(with: Data(row[3].utf8)) as? [Any]
                        else { throw FinanceError.invalid }
                        let source = body.count == 4 ? body[3] as? String ?? "" : ""
                        if let previous = origins[row[0]], previous != source { throw FinanceError.invalid }
                        origins[row[0]] = source
                        if ps.isEmpty && !source.isEmpty {
                            guard origins[source] == "", ops[id]!.dependencies.map(root).contains(where: { dep in
                                ops[dep]?.body.changes.contains(where: {
                                    $0[0] == source && $0[1] == "posting" && $0[3] != #"["void"]"#
                                }) == true
                            }) else { throw FinanceError.invalid }
                        }
                    }
                    graph[row[0], default: [:]][id] = ps
                }
                guard let vote=ops[id] else { throw FinanceError.corrupt }
                let inherited=checkWide && vote.parents.contains { linkedHistory.contains(root($0)) }
                if inherited || renaming || (vote.affected_ids.count>1 && vote.body.changes.contains(where:{ $0[1]=="posting" || $0[1]=="budget" })) {
                    linkedHistory.insert(id)
                }
                if checkWide,vote.kind=="entity.resolve",vote.affected_ids.count>64 || inherited {
                    // Only the causal inputs were visible when this choice was approved.
                    var past=Set<String>()
                    var todo=Array(edges[id] ?? [])
                    while let next=todo.popLast() {
                        if past.insert(next).inserted { todo.append(contentsOf:edges[next] ?? []) }
                    }
                    let inputs=all.filter { past.contains(root($0.key)) }
                    let before=try replayCore(inputs,commands:commands,book:book,checkWide:false)
                    guard vote.affected_ids.count<=64 || before.values.values.contains(where:{ $0.kind=="preference" }),
                          before.linked(vote.affected_ids[0])==Set(vote.affected_ids) else { throw FinanceError.invalid }
                    let rows=vote.body.changes.map { [$0[0],$0[1],parents($0).map(root).sorted().joined(separator:","),$0[3]] }
                    let normalized=Edit(schema_version:"1",rules_version:"1",book_id:book,op_id:id,command_id:vote.command_id,
                                        kind:vote.kind,affected_ids:vote.affected_ids,parents:vote.parents,dependencies:[],
                                        body:.init(changes:rows))
                    if vote.affected_ids.count>1 { try before.requireReviewedChoice(normalized) }
                }
            }
            for next in children[id] ?? [] {
                degrees[next]! -= 1
                if degrees[next] == 0 { queue.append(next) }
            }
        }
        guard ordered.count == ops.count else { throw FinanceError.corrupt }
        var frozen = Set<String>()
        for (entity,versions) in graph {
            let kinds = Set(versions.keys.compactMap { id in lookup(id,entity)?[1] })
            guard kinds.count == 1 else { throw FinanceError.invalid }
            func tips(_ ids: Set<String>) -> [String] {
                ids.subtracting(ids.flatMap { versions[$0] ?? [] }).sorted()
            }
            func past(_ id: String) -> Set<String> {
                var seen = Set<String>(), todo = [id]
                while let next = todo.popLast() {
                    if seen.insert(next).inserted { todo += versions[next] ?? [] }
                }
                return seen
            }
            for (operation, parents) in versions where ops[operation]?.kind == "entity.resolve" {
                let known = Set(ops[operation]!.parents.map(root).filter { versions[$0] != nil })
                let missing = known.subtracting(parents)
                if !missing.isEmpty {
                    var visited = Set<String>(), todo = parents
                    while let key = todo.popLast() {
                        if visited.insert(key).inserted { todo += versions[key] ?? [] }
                    }
                    guard missing.isSubset(of: visited) else { throw FinanceError.invalid }
                }
            }
            for parents in versions.values where parents.count > 1 {
                let selected = Set(parents)
                var todo = parents.flatMap { versions[$0] ?? [] }, seen = Set<String>()
                while let next = todo.popLast() {
                    guard !selected.contains(next) else { throw FinanceError.invalid }
                    if seen.insert(next).inserted { todo += versions[next] ?? [] }
                }
            }
            var leaves = tips(Set(versions.keys))
            view.heads[entity] = leaves
            if leaves.count == 1 { continue }
            view.conflicts.insert(entity)
            for op in leaves {
                guard let row = lookup(op,entity) else { throw FinanceError.invalid }
                view.options[entity, default: [:]][op] = Cell(kind: row[1], value: row[3], operation: op)
            }
            while leaves.count > 1 {
                var common = past(leaves[0])
                for leaf in leaves.dropFirst() { common.formIntersection(past(leaf)) }
                leaves = tips(common)
            }
            frozen.formUnion(Set(versions.keys).subtracting(leaves.first.map(past) ?? []))
        }
        for id in ordered where !view.waiting.contains(id) {
            if frozen.contains(id) || !edges[id]!.isDisjoint(with: frozen) { frozen.insert(id); continue }
            for row in ops[id]!.body.changes {
                view.values[row[0]] = Cell(kind: row[1], value: row[3], operation: id)
            }
        }
        var linked = [String:Set<String>]()
        for op in frozen {
            guard let ids = ops[op]?.affected_ids, ids.count > 1 else { continue }
            let anchor=ids[0]
            linked[anchor,default: []].formUnion(ids)
            for key in ids.dropFirst() { linked[key,default: []].insert(anchor) }
        }
        for first in view.conflicts where view.components[first] == nil {
            var todo = [first], keys: Set<String> = [first]
            while let key = todo.popLast() {
                for other in linked[key] ?? [] where keys.insert(other).inserted { todo.append(other) }
            }
            for key in keys {
                view.components[key] = keys
                for op in view.heads[key] ?? [] {
                    guard let row = lookup(op,key) else { throw FinanceError.invalid }
                    view.options[key, default: [:]][op] = Cell(kind: row[1], value: row[3], operation: op)
                }
            }
        }
        view.bookID = book
        view.blocked = frozen
        view.history = all
        return view
    }
}
#endif
