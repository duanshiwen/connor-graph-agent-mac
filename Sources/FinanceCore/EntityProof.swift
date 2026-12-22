#if FINANCE_ISOLATED_TESTS
import Foundation
import CryptoKit

struct EntityProof: Sendable {
    let fields:[String]
    var stale=false
    var tx:String { fields[0] }
    var version:String? { fields.count==4 ? fields[3] : nil }
    var protectedSummary:String {
        let state=version==nil ? "已解绑" : stale ? "流水版本已变，请重新核对" : "原件未核验"
        return "流水 \(tx) · \(fields[2]) 字节 · 摘要 \(fields[1].prefix(12)) · "+state
    }
    init(_ book:String,_ id:String,_ raw:String) throws {
        let f=try JSONDecoder().decode([String].self,from:Data(raw.utf8))
        guard (3...4).contains(f.count),PostingDigests.validID(f[0]),f[1].utf8.count==64,
              f[1].utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              let n=Int(f[2]),(1...16777216).contains(n),String(n)==f[2],
              f.count==3 || PostingDigests.validID(f[3]),
              try EntityEntry.identity(book,"proof",f[0]+"/"+f[1])==id,
              try PostingDigests.entityCanonical(Data(raw.utf8))==raw else { throw FinanceError.invalid }
        fields=f
    }
    static func hash(_ bytes:Data)->String {
        SHA256.hash(data:bytes).map { String(format:"%02x",$0) }.joined()
    }
    func matches(_ data:Data)->Bool {
        version != nil && !stale && fields[2]==String(data.count) && fields[1]==Self.hash(data)
    }
    static func change(_ view:EntityStream,_ target:String,bytes:Data?) throws -> EntityStream.Edit {
        let ledger=try EntityLedger(view)
        let fields:[String],id:String
        if let bytes {
            guard (1...16777216).contains(bytes.count),
                  ledger.ledger.transactions.contains(where:{$0.id==target}),
                  let op=view.values[target]?.operation else { throw FinanceError.invalid }
            let digest=hash(bytes)
            id=try EntityEntry.identity(view.bookID,"proof",target+"/"+digest)
            fields=[target,digest,String(bytes.count),op]
        } else {
            guard let prior=ledger.proofs[target],prior.version != nil else { throw FinanceError.invalid }
            id=target
            fields=Array(prior.fields.prefix(3))
        }
        let raw=try PostingDigests.entityCanonical(JSONEncoder().encode(fields))
        let parents=view.heads[id] ?? []
        guard try !view.sameAssociation(id,fields) else { throw FinanceError.duplicate }
        return .init(schema_version:"1",rules_version:"1",book_id:view.bookID,op_id:financeID(),command_id:financeID(),
                     kind:"entity.write",affected_ids:[id],parents:parents,dependencies:Array(fields.dropFirst(3)),
                     body:.init(changes:[[id,"proof",parents.joined(separator:","),raw]]))
    }
}
#endif
