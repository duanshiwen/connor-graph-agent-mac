import Foundation

struct PortfolioPermission:Sendable {
    let accountAlias,instrumentAlias,action:String
    let account,instrument,cash,income:String
    let scale:Int
    struct Watch:Sendable { let id,market:String;let parent:String? }
    var watch:Watch?
}

struct PortfolioIntent {
    let mutation:Mutation
    let detail:String

    // Base-ten digits keep all 37 possible significant places until the exact scale check.
    private struct Positive {
        let digits:[Int]
        let scale:Int
        init(_ raw:String?) throws {
            guard let raw,raw.utf8.count<=38 else { throw FinanceError.invalid }
            let parts=raw.split(separator:".",omittingEmptySubsequences:false)
            guard (1...2).contains(parts.count),(1...19).contains(parts[0].count),
                  parts[0].count==1 || parts[0].first != "0",
                  parts.count==1 || (1...18).contains(parts[1].count),
                  parts.allSatisfy({ $0.utf8.allSatisfy { (48...57).contains($0) } })
            else { throw FinanceError.invalid }
            digits=parts.joined().utf8.reversed().map { Int($0)-48 }
            scale=parts.count==1 ? 0:parts[1].count
            guard digits.contains(where:{ $0>0 }) else { throw FinanceError.invalid }
        }
        func exact(_ target:Int,times other:Positive?=nil) throws -> Int64 {
            let rhs=other?.digits ?? [1]
            var product=Array(repeating:0,count:digits.count+rhs.count)
            for (i,a) in digits.enumerated() {
                for (j,b) in rhs.enumerated() { product[i+j]+=a*b }
            }
            for i in 0..<(product.count-1) {
                product[i+1]+=product[i]/10
                product[i]%=10
            }
            let drop=scale+(other?.scale ?? 0)-target
            guard product.prefix(max(0,drop)).allSatisfy({ $0==0 }) else { throw FinanceError.invalid }
            let text=product.dropFirst(max(0,drop)).reversed().map { String($0) }.joined()
                + String(repeating:"0",count:max(0,-drop))
            guard let value=Int64(text),value>0 else { throw FinanceError.invalid }
            return value
        }
    }

    init(_ raw:Data,permission p:PortfolioPermission,journal:Journal) throws {
        try PostingDigests.checkStringObject(raw)
        guard let root=try JSONSerialization.jsonObject(with:raw) as? [String:Any],
              Set(root.keys)==["tool","arguments"],root["tool"] as? String=="finance.portfolio.prepare",
              let args=root["arguments"] as? [String:Any],Set(args.keys)==["action","account_id","instrument_id","fields"],
              args["action"] as? String==p.action,args["account_id"] as? String==p.accountAlias,
              args["instrument_id"] as? String==p.instrumentAlias,BookingIntent.validID(p.accountAlias),
              BookingIntent.validID(p.instrumentAlias),(0...18).contains(p.scale),
              let fields=args["fields"] as? [String:String] else { throw FinanceError.invalid }
        if let permission=p.watch {
            let row=journal.currentWatch(permission.id)
            let old=row?.command.observation?.snapshot
            guard row?.id==permission.parent,["watch","unwatch","note"].contains(p.action),
                  journal.ledger.accounts[p.account] == .asset,!journal.archived.contains(p.account),
                  old==nil || (old?.market==permission.market && old?.instrument==p.instrument && old?.currency==journal.ledger.currency)
            else { throw FinanceError.stale }
            let enabled=old?.watch ?? false
            let note:String
            let change:String
            if p.action=="note" {
                guard fields.count==1,let value=fields["note"],value.unicodeScalars.count<=512,
                      !value.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,value != old?.note
                else { throw FinanceError.invalid }
                note=value
                change="原笔记 "+(old?.note ?? "")+"\n新笔记 "+value
            } else {
                guard fields.isEmpty,enabled != (p.action=="watch") else { throw FinanceError.invalid }
                note=old?.note ?? ""
                change=enabled ? "移出自选，保留笔记":"加入自选"
            }
            let snapshot=WatchSnapshot(id:permission.id,instrument:p.instrument,market:permission.market,
                currency:journal.ledger.currency,watch:p.action=="note" ? enabled:!enabled,note:note,quotes:old?.quotes ?? [])
            try snapshot.validate()
            let revision=WatchRevision(snapshot:snapshot,parent:permission.parent)
            mutation=try Mutation(requestID:financeID(),bookID:journal.bookID,currency:journal.ledger.currency,changes:[],observation:revision)
            detail="\(p.account) · \(permission.market)/\(p.instrument) · \(change)\n保留 \(snapshot.quotes.count) 条报价。不影响持仓和现金。"
            return
        }
        guard let day=fields["business_date"],validDate(day),fields["currency"]==journal.ledger.currency.rawValue
        else { throw FinanceError.invalid }
        let currency=journal.ledger.currency
        let keys=Set(fields.keys)
        let key=HoldingKey(account:p.account,instrument:p.instrument,currency:currency)
        let parent=journal.history.values.filter { $0.command.investment?.key==key }.max { ($0.sequence ?? 0)<($1.sequence ?? 0) }?.id
        func minor(_ value:String?) throws -> String {
            guard let value,let n=Int64(value),n>0,String(n)==value else { throw FinanceError.invalid }
            return value
        }
        var quote:Holding.Price?
        var trade:Trade?
        let description:String
        switch p.action {
        case "buy","sell":
            guard keys.isSubset(of:["business_date","currency","units_decimal","price","fee_minor"]),
                  let kind=Trade.Kind(rawValue:p.action),let quantity=fields["units_decimal"],let price=fields["price"]
            else { throw FinanceError.invalid }
            let amount=try Positive(quantity)
            let units=try amount.exact(p.scale)
            let gross=try amount.exact(currency.scale,times:Positive(price))
            let fee=try fields["fee_minor"].map { try minor($0) } ?? "0"
            trade=Trade(id:financeID(),date:day,kind:kind,units:String(units),gross:String(gross),fee:fee)
            description=(p.action=="buy" ? "买入":"卖出")+" \(quantity) × \(price) · 成交额 \(gross) · 费用 \(fee)"
        case "dividend":
            guard keys==["business_date","currency","amount_minor"] else { throw FinanceError.invalid }
            let value=try minor(fields["amount_minor"])
            trade=Trade(id:financeID(),date:day,kind:.dividend,units:"0",gross:value,fee:"0")
            description="股息 "+value
        case "quote":
            guard keys==["business_date","currency","price"] else { throw FinanceError.invalid }
            let price=try Positive(fields["price"]).exact(currency.scale)
            quote=Holding.Price(date:day,source:"手工录入",minor:price)
            description="手工报价 \(price) · 仅限当日"
        default:throw FinanceError.denied
        }
        let item=Investment(key:key,scale:p.scale,cash:p.cash,income:p.income,trade:trade,quote:quote,parent:parent)
        mutation=try journal.investmentMutation(item,request:trade?.id ?? financeID())
        let rows=mutation.changes.flatMap { $0.replacement?.entries ?? [] }.map { $0.account+" "+String($0.amount) }
        detail="\(day) · \(p.account) · \(p.instrument) · \(currency.rawValue) 最小单位\n"+description+"\n" +
            rows.joined(separator:"\n")+"\n仅记录已发生的业务，不下单。"
    }
}
