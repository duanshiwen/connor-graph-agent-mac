import Foundation

enum PeriodReport {
    enum Kind:String,CaseIterable,Sendable {case week,month,year}
    enum Column:String,CaseIterable,Sendable {case metric,current,previous,delta,currency,range}
    struct Bounds:Sendable {let kind:Kind;let from,until,previousFrom,previousUntil:String}
    struct Snapshot:Sendable {
        let bounds:Bounds;let currency,timezone,coverage:String
        let current,previous:Statement
        let opening,previousOpening:Int64?
        let knownOpening,knownPreviousOpening:Int64
        let rows:[Posting]
        var metrics:[String] {["income","expense","surplus","cash_flow","opening","closing"]}
        func amount(_ name:String,prior:Bool)->Int64? {
            let report=prior ? previous:current
            switch name {case "income":return report.income;case "expense":return report.expense;case "surplus":return report.surplus
            case "cash_flow":return report.cashFlow;case "opening":return prior ? previousOpening:opening;case "closing":return report.netAssets;default:return nil}
        }
        func difference(_ name:String)throws->Int64? {guard let a=amount(name,prior:false),let b=amount(name,prior:true) else {return nil};return try checked(Decimal(a)-Decimal(b))}
    }
    static func bounds(_ kind:Kind,anchor:String)throws->Bounds {
        guard validDate(anchor) else {throw FinanceError.invalid}
        var calendar=Calendar(identifier:.iso8601);calendar.timeZone=TimeZone(secondsFromGMT:0)!
        let pieces=anchor.split(separator:"-").map{Int($0)!}
        guard let date=calendar.date(from:DateComponents(year:pieces[0],month:pieces[1],day:pieces[2])) else {throw FinanceError.invalid}
        func text(_ date:Date)->String {let p=calendar.dateComponents([.year,.month,.day],from:date);return String(format:"%04d-%02d-%02d",p.year!,p.month!,p.day!)}
        let start:Date;let component:Calendar.Component;let count:Int
        switch kind {
        case .week:start=calendar.date(byAdding:.day,value:-((calendar.component(.weekday,from:date)+5)%7),to:date)!;component = .day;count=7
        case .month:start=calendar.date(from:DateComponents(year:pieces[0],month:pieces[1],day:1))!;component = .month;count=1
        case .year:start=calendar.date(from:DateComponents(year:pieces[0],month:1,day:1))!;component = .year;count=1
        }
        guard let end=calendar.date(byAdding:component,value:count,to:start),let prior=calendar.date(byAdding:component,value:-count,to:start),
              validDate(text(start)),validDate(text(end)),validDate(text(prior)) else {throw FinanceError.invalid}
        return Bounds(kind:kind,from:text(start),until:text(end),previousFrom:text(prior),previousUntil:text(start))
    }
    static func build(_ ledger:Ledger,liquid:Set<String>,unknown:Set<String>,kind:Kind,anchor:String)throws->Snapshot {
        let b=try bounds(kind,anchor:anchor)
        let current=try ledger.statement(from:b.from,until:b.until,liquid:liquid,unknown:unknown)
        let previous=try ledger.statement(from:b.previousFrom,until:b.previousUntil,liquid:liquid,unknown:unknown)
        func opening(_ until:String)throws->(net:Int64?,known:Int64) {
            if until=="0001-01-01" {return (unknown.isEmpty ? 0:nil,0)}
            let prior=try ledger.statement(from:"0001-01-01",until:until,liquid:liquid,unknown:unknown)
            return (prior.netAssets,prior.knownAssets)
        }
        let start=try opening(b.from),prior=try opening(b.previousFrom)
        let days=ledger.transactions.map(\.business_date)
        let coverage="仅含当前资料源已生效记录；最早 "+(days.min() ?? "无记录")+"，最晚 "+(days.max() ?? "无记录")+"。未证明账单已完整导入，未来期间亦只展示现有记录。"
        return Snapshot(bounds:b,currency:ledger.currency.rawValue,timezone:ledger.timezone,coverage:coverage,current:current,previous:previous,
            opening:start.net,previousOpening:prior.net,knownOpening:start.known,knownPreviousOpening:prior.known,
            rows:ledger.transactions.filter{$0.business_date>=b.from && $0.business_date<b.until}.sorted{($0.business_date,$0.id)<($1.business_date,$1.id)})
    }
    static func csv(_ report:Snapshot,columns:Set<Column>,maskDates:Bool,maskAmounts:Bool)throws->Data {
        guard !columns.isEmpty else {throw FinanceError.invalid}
        let selected=Column.allCases.filter{columns.contains($0)}
        func cell(_ text:String)->String {"\""+text.replacingOccurrences(of:"\"",with:"\"\"")+"\""}
        var lines=[selected.map{$0.rawValue}.map(cell).joined(separator:",")]
        for metric in report.metrics {
            let a=report.amount(metric,prior:false),b=report.amount(metric,prior:true),d=try report.difference(metric)
            func amount(_ n:Int64?)->String {maskAmounts ? "***":n.map(String.init) ?? "unknown"}
            let row=selected.map {column -> String in switch column {
                case .metric:return metric;case .current:return amount(a);case .previous:return amount(b);case .delta:return amount(d);case .currency:return report.currency
                case .range:return maskDates ? "***":report.bounds.from+"/"+report.bounds.until+";"+report.bounds.previousFrom+"/"+report.bounds.previousUntil
            }}
            lines.append(row.map(cell).joined(separator:","))
        }
        return Data((lines.joined(separator:"\r\n")+"\r\n").utf8)
    }
}
