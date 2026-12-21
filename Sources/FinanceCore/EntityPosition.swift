#if FINANCE_ISOLATED_TESTS
import Foundation

struct EntityPosition:Sendable {
    let fields:[String]
    let value:HoldingValue
    var suspended=false
    init(_ book:String,_ id:String,_ raw:String,through:String?=nil) throws {
        func code(_ s:String)->Bool {
            (1...24).contains(s.utf8.count) && s.utf8.allSatisfy { (97...122).contains($0) }
        }
        func minor(_ s:String) throws -> Int64 {
            guard let n=Int64(s),(0...999999999).contains(n),String(n)==s else { throw FinanceError.invalid }
            return n
        }
        let f=try JSONDecoder().decode([String].self,from:Data(raw.utf8))
        guard (10...388).contains(f.count),(f.count-4)%6==0,code(f[0]),code(f[1]),f[5]=="buy",
              ["CNY","USD"].contains(f[2]),let unit=Currency(rawValue:f[2]),
              try EntityEntry.identity(book,"position",f[0]+"/"+f[1])==id,
              try PostingDigests.entityCanonical(Data(raw.utf8))==raw else { throw FinanceError.invalid }
        let scale=try minor(f[3])
        guard scale<=6 else { throw FinanceError.invalid }
        var events=[Trade]()
        var quote:Holding.Price?
        var last=""
        for i in stride(from:4,to:f.count,by:6) {
            let date=f[i],kind=f[i+1],source=f[i+5]
            let units=try minor(f[i+2]),gross=try minor(f[i+3]),fee=try minor(f[i+4])
            guard code(source),validDate(date),date>=last,gross>0,kind=="buy" || fee<=gross else { throw FinanceError.invalid }
            last=date
            if kind=="quote" {
                guard units==0,fee==0,quote?.date != date else { throw FinanceError.invalid }
                quote=Holding.Price(date:date,source:source,minor:gross)
            } else {
                guard let action=Trade.Kind(rawValue:kind) else { throw FinanceError.invalid }
                events.append(Trade(id:String(i),date:date,kind:action,units:f[i+2],gross:f[i+3],fee:f[i+4]))
            }
        }
        let key=HoldingKey(account:f[0],instrument:f[1],currency:unit)
        value=try Holding(key:key,unitScale:Int(scale),events:events,price:quote).project(through:through ?? last)
        fields=f
    }
    func through(_ date:String,book:String,id:String) throws -> EntityPosition? {
        var count=4
        while count<fields.count && fields[count]<=date { count+=6 }
        guard count>4 else { return nil }
        let raw=try PostingDigests.entityCanonical(JSONEncoder().encode(Array(fields.prefix(count))))
        var item=try EntityPosition(book,id,raw,through:date)
        item.suspended=suspended
        return item
    }

    private func match(_ kind:String,_ raw:String)->Int {
        guard kind=="account" || kind=="preference",
              let a=try? JSONDecoder().decode([String].self,from:Data(raw.utf8)) else { return 0 }
        if kind=="account" { return a.count==4 && a[0]==fields[0] && a[1]=="asset" && a[3]=="open" ? 1 : 0 }
        return a.count==2 && a[0]==fields[2] ? 2 : 0
    }
    func verify(parents:[String],refs:[EntityStream.Edit]) throws {
        var mask=0
        for edit in refs {
            let item=edit.body.changes.reduce(0) { $0 | match($1[1],$1[3]) }
            guard item != 0 else { throw FinanceError.invalid }
            mask |= item
        }
        guard mask==3,parents.count<=1 else { throw FinanceError.invalid }
        if let prior=parents.first {
            let old=try JSONDecoder().decode([String].self,from:Data(prior.utf8))
            guard fields.dropLast(6).elementsEqual(old) else { throw FinanceError.invalid }
        } else if fields.count != 10 { throw FinanceError.invalid }
    }
    static func preview(_ view:EntityStream,_ fields:[String]) throws -> EntityStream.Edit {
        guard fields.count==9 else { throw FinanceError.invalid }
        return try append(view,account:fields[0],instrument:fields[1],scale:fields[2],event:Array(fields.dropFirst(3)))
    }

    static func append(_ view:EntityStream,account:String,instrument:String,scale:String,event:[String]) throws -> EntityStream.Edit {
        let ledger=try EntityLedger(view)
        let id=try EntityEntry.identity(view.bookID,"position",account+"/"+instrument)
        let old=ledger.positions[id]
        guard event.count==6,old==nil || (old?.suspended==false && old?.fields[3]==scale) else { throw FinanceError.invalid }
        let fields=(old?.fields ?? [account,instrument,ledger.ledger.currency.rawValue,scale])+event
        let value=try PostingDigests.entityCanonical(JSONEncoder().encode(fields))
        let item=try EntityPosition(view.bookID,id,value)
        var deps=Set<String>(),mask=0
        for cell in view.values.values {
            let role=item.match(cell.kind,cell.value)
            if role != 0 { deps.insert(cell.operation); mask |= role }
        }
        guard mask==3 else { throw FinanceError.invalid }
        let parents=view.heads[id] ?? []
        return .init(schema_version:"1",rules_version:"1",book_id:view.bookID,op_id:financeID(),command_id:financeID(),
                     kind:"entity.write",affected_ids:[id],parents:parents,dependencies:deps.sorted(),
                     body:.init(changes:[[id,"position",parents.joined(separator:","),value]]))
    }
}
#endif
