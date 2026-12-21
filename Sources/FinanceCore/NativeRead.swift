import Foundation

struct NativeRead: Sendable {
    let tool,alias,from,until:String
    let accounts,categories:[String:String]
    var preference:String?
    var tags:[String:String]=[:]
    var metrics:[String]=[]
    var evidence:String?
    var selected:Set<String>?
    var reportKind:String?=nil,assumption:String?=nil,scenario:String?=nil,version:String?=nil

    struct Result:Sendable {
        let lines:[String]
        var next:String?
    }

    private func report(_ args:[String:Any],_ journal:Journal) throws -> Result {
        guard let reportKind,args["kind"] as? String==reportKind,args["book_ids"] as? [String]==[alias],
              args["report_currency"] as? String==journal.ledger.currency.rawValue,
              args["period"] as? [String:String]==["from":from,"to_exclusive":until],
              Set(args.keys)==Set(["kind","book_ids","period","report_currency"]+(reportKind=="scenario" ? ["assumptions_ref"]:[]))
        else { throw FinanceError.invalid }
        var lines=["\(from) 至 \(until) 前 · \(journal.ledger.currency.rawValue) 最小单位"]
        let dates=Dictionary(uniqueKeysWithValues:journal.ledger.transactions.map { ($0.id,$0) })
        switch reportKind {
        case "assets":
            let unknown=journal.unknown.union(journal.openingDates.filter { $0.value>=until }.keys)
            let totals=try journal.ledger.statement(from:from,until:until,liquid:journal.liquid,unknown:unknown)
            lines.append(totals.netAssets.map { "期末账面净资产 \($0)" } ?? "期末账面净资产待核对")
            for (ref,key) in accounts.sorted(by:{ $0.key<$1.key }) {
                lines.append(ref+" · "+(totals.balances[key].map(String.init) ?? "待核对"))
            }
        case "plan":
            var due=Decimal.zero
            for id in (journal.scheduleRequests ?? [:]).keys.sorted() {
                guard let version=try journal.scheduleReview(id),version.stale.isEmpty else { throw FinanceError.stale }
                for item in version.schedule.occurrences where item.due>=from && item.due<until {
                    let amount=version.schedule.plan.minor
                    let status:String
                    if item.skipped { status="跳过" }
                    else if let paid=item.matched,let date=dates[paid]?.business_date,date<until { status="已付" }
                    else { status="未付";due+=Decimal(amount) }
                    lines.append("\(item.id.original) → \(item.due) · \(amount) · \(status)")
                }
            }
            lines.append("本期到期未付 \(try checked(due))")
        case "claim":
            guard try journal.currentClaims().staleTransactions.isEmpty else { throw FinanceError.stale }
            var advance=Decimal.zero,received=Decimal.zero,personal=Decimal.zero,balance=Decimal.zero
            if let request=journal.claimRevisionID {
                guard let revision=journal.history[request]?.command.claims else { throw FinanceError.corrupt }
                for claim in revision.claims {
                    for (isAdvance,links) in [(true,claim.lines),(false,claim.settlements)] {
                        for link in links {
                            guard let posting=dates[link.transaction],let n=Int64(link.minor),n>0 else { throw FinanceError.stale }
                            if posting.business_date>=until { continue }
                            balance+=Decimal(isAdvance ? n : -n)
                            if posting.business_date<from { continue }
                            if isAdvance { advance+=Decimal(n) }
                            else if posting.entries.contains(where:{journal.ledger.accounts[$0.account] == .expense}) { personal+=Decimal(n) }
                            else { received+=Decimal(n) }
                        }
                    }
                }
            }
            lines+=["本期垫付 \(advance)","本期回款 \(received)","本期转自付 \(personal)","期末未收 \(balance)"]
        case "scenario":
            guard let assumption,BookingIntent.validID(assumption),args["assumptions_ref"] as? String==assumption,
                  let scenario,let version,let head=journal.scenarioHistory(scenario).last,head.id==version,
                  let input=head.command.scenario?.scenario,from.hasSuffix("-01"),until.hasSuffix("-01"),
                  let start=Int(from.prefix(4)),let month=Int(from.dropFirst(5).prefix(2)) else { throw FinanceError.stale }
            func label(_ offset:Int) -> String {
                let n=start*12+month-1+offset
                return String(format:"%04d-%02d",n/12,n%12+1)
            }
            guard label(input.months.count)+"-01"==until else { throw FinanceError.invalid }
            let forecast=try input.project()
            lines.append("情景期初 "+input.opening)
            for (i,n) in forecast.balances.enumerated() { lines.append(label(i)+" 模拟期末 \(n)") }
            lines.append(forecast.firstShortfall.map { "第 \($0) 月首次不足" } ?? "期间无不足")
        default:throw FinanceError.invalid
        }
        return Result(lines:lines)
    }

    func validate(_ journal:Journal) throws {
        guard BookingIntent.validID(alias), validDate(from),validDate(until),from<until,
              Set(accounts.keys).isDisjoint(with:categories.keys),
              accounts.allSatisfy({ item in BookingIntent.validID(item.key) && journal.ledger.accounts[item.value].map { $0 == .asset || $0 == .liability } == true }),
              categories.allSatisfy({ item in BookingIntent.validID(item.key) && journal.ledger.accounts[item.value].map { $0 == .expense || $0 == .income } == true })
        else { throw FinanceError.invalid }
    }

    func render(_ raw:Data,_ journal:Journal,cursor:String?,offset:Int,filter:inout Data?) throws -> Result {
        try PostingDigests.checkStringObject(raw,pageLimit:tool=="finance.transactions")
        guard let root=try JSONSerialization.jsonObject(with:raw) as? [String:Any],
              Set(root.keys)==["tool","arguments"],root["tool"] as? String==tool,
              let args=root["arguments"] as? [String:Any] else { throw FinanceError.invalid }
        switch tool {
        case "finance.report":return try report(args,journal)
        case "finance.context":
            guard args.isEmpty || args as? [String:String]==["book_id":alias] else { throw FinanceError.invalid }
            return Result(lines:["账本 \(alias) · \(journal.ledger.currency.rawValue)",
                                 "账户 "+accounts.keys.sorted().joined(separator:"、"),
                                 "分类 "+categories.keys.sorted().joined(separator:"、")])
        case "finance.preference.list":
            guard let preference,args as? [String:String]==["scope":preference] else { throw FinanceError.invalid }
            switch preference {
            case "display":return Result(lines:[journal.preferences.grain == .week ? "按周":"按日"])
            case "category":return Result(lines:categories.keys.sorted())
            case "tag":
                guard (1...256).contains(tags.count),Set(tags.values).count==tags.count else { throw FinanceError.denied }
                let values=try tags.keys.sorted().map { alias -> String in
                    guard BookingIntent.validID(alias),let item=journal.preferences.labels?.items.first(where:{ $0.id==tags[alias] }) else { throw FinanceError.stale }
                    return alias+" · "+item.name+(item.archived ? "（已归档）":"")
                }
                return Result(lines:values)
            default:throw FinanceError.invalid
            }
        case "finance.summary":
            guard Set(args.keys)==["book_id","from","to_exclusive","metrics","group_by","filters"],
                  args["book_id"] as? String==alias,args["from"] as? String==from,args["to_exclusive"] as? String==until,
                  args["group_by"] as? String=="none",(args["filters"] as? [String:Any])?.isEmpty==true,
                  !metrics.isEmpty,Set(metrics).count==metrics.count,args["metrics"] as? [String]==metrics else { throw FinanceError.invalid }
            let unknown=journal.unknown.union(journal.openingDates.filter { $0.value>=until }.keys)
            let totals=try journal.ledger.statement(from:from,until:until,liquid:journal.liquid,unknown:unknown)
            var lines=["\(from) 至 \(until) 前 · \(journal.ledger.currency.rawValue) 最小单位"]
            for metric in metrics {
                switch metric {
                case "expense":lines.append("费用 \(totals.expense)")
                case "income":lines.append("收入 \(totals.income)")
                case "surplus":lines.append("结余 \(totals.surplus)")
                case "cash_flow":lines.append("现金流 \(totals.cashFlow)")
                case "net_assets":lines.append(totals.netAssets.map { "净资产 \($0)" } ?? "净资产待核对")
                case "debt":lines.append(unknown.contains(where:{journal.ledger.accounts[$0] == .liability}) ? "负债待核对":"负债 \(totals.debt)")
                case "balance":
                    guard !accounts.isEmpty else { throw FinanceError.invalid }
                    for (ref,key) in accounts.sorted(by:{ $0.key<$1.key }) {
                        lines.append(ref+" 余额 "+(totals.balances[key].map(String.init) ?? "待核对"))
                    }
                default: throw FinanceError.invalid
                }
            }
            return Result(lines:lines)
        case "finance.transactions":
            guard Set(args.keys).isSubset(of:["book_id","filters","evidence_ref","limit","cursor"]),
                  args["book_id"] as? String==alias,
                  args["cursor"]==nil ? cursor==nil : cursor != nil && args["cursor"] as? String==cursor
            else { throw FinanceError.invalid }
            let limit=args["limit"]==nil ? 20 : (args["limit"] as? Int ?? 0)
            guard (1...50).contains(limit) else { throw FinanceError.invalid }
            var query=PostingSearch(status:.active,from:from,until:until)
            var funds=Set<String>(),flows=Set<String>()
            if let evidence {
                guard BookingIntent.validID(evidence),args["evidence_ref"] as? String==evidence,args["filters"]==nil,
                      selected?.isEmpty==false else { throw FinanceError.invalid }
            } else {
                guard args["evidence_ref"]==nil,selected==nil,let fields=args["filters"] as? [String:Any],
                      Set(fields.keys).isSubset(of:["from","to_exclusive","status","account_ids","category_ids","min_minor","max_minor"]),
                      fields["from"] as? String==from,fields["to_exclusive"] as? String==until else { throw FinanceError.invalid }
                let data=try JSONSerialization.data(withJSONObject:fields,options:.sortedKeys)
                guard filter==nil || filter==data else { throw FinanceError.stale }
                filter=data
                func text(_ key:String) throws -> String {
                    if fields[key]==nil { return "" }
                    guard let value=fields[key] as? String,!value.isEmpty else { throw FinanceError.invalid }
                    return value
                }
                switch try text("status") {
                case "reversed":query.status = .revoked
                case "","posted":break
                default:throw FinanceError.invalid
                }
                query.minimum=try text("min_minor")
                query.maximum=try text("max_minor")
                func resolve(_ key:String,_ allowed:[String:String]) throws -> Set<String> {
                    if fields[key]==nil { return [] }
                    guard let ids=fields[key] as? [String],(1...100).contains(ids.count) else { throw FinanceError.invalid }
                    let values=Set(ids.compactMap { allowed[$0] })
                    guard values.count==ids.count else { throw FinanceError.invalid }
                    return values
                }
                funds=try resolve("account_ids",accounts)
                flows=try resolve("category_ids",categories)
            }
            let matches=try query.results(in:journal).filter { hit in
                let keys=Set(hit.posting.entries.map(\.account))
                return (selected?.contains(hit.id) ?? true) && (funds.isEmpty || !keys.isDisjoint(with:funds)) &&
                    (flows.isEmpty || !keys.isDisjoint(with:flows))
            }
            guard selected==nil || matches.count==selected?.count,offset<=matches.count else { throw FinanceError.stale }
            var lines=["\(query.status.rawValue) · 借方合计 · \(journal.ledger.currency.rawValue) 最小单位"]
            for row in matches.dropFirst(offset).prefix(limit) {
                lines.append("\(offset+lines.count) · \(row.posting.business_date) · \(row.debit)")
            }
            return Result(lines:lines,next:offset+limit<matches.count ? financeID():nil)
        default:throw FinanceError.invalid
        }
    }
}
