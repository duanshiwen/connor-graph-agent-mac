#if FINANCE_ISOLATED_TESTS
import Foundation

struct EntitySaving: Sendable, Equatable {
    let fields,basis:[String]
    let verified,reserved:Int64
    var suspended=false

    init(_ book:String,_ id:String,_ value:String) throws {
        func code(_ s:String)->Bool {
            (1...24).contains(s.utf8.count) && s.utf8.allSatisfy { (97...122).contains($0) }
        }
        func amount(_ s:String) throws -> Int64 {
            guard let n=Int64(s),(0...999999999999).contains(n),String(n)==s else { throw FinanceError.invalid }
            return n
        }
        let f=try JSONDecoder().decode([String].self,from:Data(value.utf8))
        guard (4...36).contains(f.count),f.count%2==0,code(f[0]),["CNY","USD"].contains(f[1]),
              try PostingDigests.entityCanonical(Data(value.utf8))==value,
              try EntityEntry.identity(book,"saving",f[0])==id else { throw FinanceError.invalid }
        verified=try amount(f[2])
        let refs=f[3].isEmpty ? [] : f[3].components(separatedBy:",")
        guard refs.count<=128,Set(refs).sorted()==refs,refs.allSatisfy({PostingDigests.validID($0)}),
              f.count==4 ? refs.isEmpty && verified==0 : !refs.isEmpty else { throw FinanceError.invalid }
        var total:Int64=0
        for i in stride(from:4,to:f.count,by:2) {
            let n=try amount(f[i+1])
            guard n>0,code(f[i]),i==4 || f[i-2]<f[i] else { throw FinanceError.invalid }
            total+=n
        }
        guard total<=verified else { throw FinanceError.invalid }
        fields=f
        reserved=total
        basis=refs
    }

    private static func role(_ account:String,_ currency:String,_ type:String,_ raw:String)->Int {
        guard ["account","preference","posting"].contains(type),
              let f=try? JSONSerialization.jsonObject(with:Data(raw.utf8)) as? [Any] else { return 0 }
        if type=="preference" { return f.count==2 && f[0] as? String==currency ? 1 : 0 }
        if type=="account" { return f.count==4 && f[0] as? String==account && f[1] as? String=="asset" && f[3] as? String=="open" ? 2 : 0 }
        guard f.count>=3,f[1] as? String==currency,let lines=f[2] as? [[String]] else { return 0 }
        return lines.contains(where:{$0.first==account}) ? 4 : 0
    }

    func validate(_ refs:[EntityStream.Edit]) throws {
        guard !basis.isEmpty else { return }
        var roles=0
        for ref in refs {
            var found=0
            for row in ref.body.changes { found |= Self.role(fields[0],fields[1],row[1],row[3]) }
            guard found != 0 else { throw FinanceError.invalid }
            roles |= found
        }
        guard roles & 3 == 3 else { throw FinanceError.invalid }
    }

    private static func current(_ view:EntityStream,_ account:String,_ currency:String)->[String] {
        Set(view.values.values.filter { role(account,currency,$0.kind,$0.value) != 0 }.map(\.operation)).sorted()
    }
    func matches(_ view:EntityStream,_ ledger:EntityLedger)->Bool {
        let account=fields[0]
        return ledger.ledger.accounts[account] == .asset && !ledger.archived.contains(account)
            && !ledger.receivables.contains(account) && ledger.suspended.isEmpty && ledger.ledger.currency.rawValue==fields[1]
            && !ledger.totals.missingOpenings.contains(account) && ledger.totals.balances[account,default:0]==verified
            && Self.current(view,account,fields[1])==basis.map({ view.aliases[$0] ?? $0 }).sorted()
    }
    static func preview(_ view:EntityStream,_ fields:[String]) throws -> EntityStream.Edit {
        guard fields.count>=2 else { throw FinanceError.invalid }
        return try revise(view,fields[0],fields[1],Array(fields.dropFirst(2)))
    }
    static func revise(_ view:EntityStream,_ account:String,_ balance:String,_ goals:[String]) throws -> EntityStream.Edit {
        let ledger=try EntityLedger(view)
        let currency=ledger.ledger.currency.rawValue
        let id=try EntityEntry.identity(view.bookID,"saving",account)
        let parents=view.heads[id] ?? []
        let deps=goals.isEmpty ? [] : current(view,account,currency)
        let fields=[account,currency,balance,deps.joined(separator:",")]+goals
        let raw=try PostingDigests.entityCanonical(JSONEncoder().encode(fields))
        let item=try EntitySaving(view.bookID,id,raw)
        guard try !view.sameAssociation(id,fields),goals.isEmpty ? parents.count==1 : item.matches(view,ledger)
        else { throw FinanceError.invalid }
        return .init(schema_version:"1",rules_version:"1",book_id:view.bookID,op_id:financeID(),command_id:financeID(),
            kind:"entity.write",affected_ids:[id],parents:parents,dependencies:deps,
            body:.init(changes:[[id,"saving",parents.joined(separator:","),raw]]))
    }
    var summary:String {
        let label=fields[0]+" · "
        if reserved==0 { return label+"已释放" }
        if suspended { return label+"分配暂停，请重新核对余额" }
        return label+"已核对 \(verified) · 预留 \(reserved) · 可分配 \(verified-reserved) · "+fields.dropFirst(4).joined(separator:" ")
    }
}
#endif
