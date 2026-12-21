#if FINANCE_ISOLATED_TESTS
import Foundation

enum EntityScenario {
    static func read(_ book:String,_ id:String,_ raw:String) throws -> CashScenario {
        let bytes=Data(raw.utf8)
        let fields=try JSONDecoder().decode([String].self,from:bytes)
        guard (6...50006).contains(fields.count),(fields.count-6)%5==0,
              try PostingDigests.entityCanonical(bytes)==raw,
              (1...32).contains(fields[0].utf8.count),fields[0].utf8.allSatisfy({(97...122).contains($0)}),
              let unit=Currency(rawValue:fields[2]),let initial=Int64(fields[3]),String(initial)==fields[3],
              (-999999999999...999999999999).contains(initial),fields[4]=="confirmed",
              let duration=Int(fields[5]),(1...120).contains(duration),String(duration)==fields[5],
              try EntityEntry.identity(book,"scenario",fields[0])==id else { throw FinanceError.invalid }
        var months=Array(repeating:[CashScenario.Item](),count:duration), last=1
        for i in stride(from:6,to:fields.count,by:5) {
            guard let index=Int(fields[i]),String(index)==fields[i],index>=last,index<=duration,
                  let kind=CashScenario.Item.Kind(rawValue:fields[i+2]),
                  let amount=Int64(fields[i+3]),amount<=999999999999,
                  ["open","settled"].contains(fields[i+4]) else { throw FinanceError.invalid }
            months[index-1].append(.init(id:fields[i+1],kind:kind,amount:fields[i+3],settled:fields[i+4]=="settled"))
            last=index
        }
        let result=CashScenario(id:id,name:fields[1],currency:unit,opening:fields[3],verified:true,months:months)
        _=try result.project()
        return result
    }

    static func revise(_ view:EntityStream,_ fields:[String]) throws -> EntityStream.Edit {
        guard fields.count>=6,!view.incompleteImports else { throw FinanceError.invalid }
        guard try EntityLedger(view).ledger.currency.rawValue==fields[2] else { throw FinanceError.invalid }
        let id=try EntityEntry.identity(view.bookID,"scenario",fields[0])
        let raw=try PostingDigests.entityCanonical(JSONEncoder().encode(fields))
        let current=try read(view.bookID,id,raw)
        if let old=view.values[id] {
            guard old.kind=="scenario",old.value != raw,try read(view.bookID,id,old.value).currency==current.currency else { throw FinanceError.invalid }
        }
        let parents=view.heads[id] ?? []
        return .init(schema_version:"1",rules_version:"1",book_id:view.bookID,op_id:financeID(),command_id:financeID(),
            kind:"entity.write",affected_ids:[id],parents:parents,dependencies:[],
            body:.init(changes:[[id,"scenario",parents.joined(separator:","),raw]]))
    }
}
#endif
