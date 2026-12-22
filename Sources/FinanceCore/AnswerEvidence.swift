import Foundation

enum AnswerEvidence {
    struct Fact:Codable,Equatable,Sendable {let ref,field,currency,amount_minor:String}
    struct Claim:Sendable {let operation,currency,amount:String;let facts:[Fact]
        var text:String {"\(operation == "value" ? "数值" : operation == "sum" ? "合计" : "差额") · \(currency) \(amount)（最小单位）"}
        var basis:String {facts.map{"\($0.ref) · \($0.field) · \($0.currency) \($0.amount_minor)"}.joined(separator:"\n")+"\n计算："+facts.map(\.ref).joined(separator:operation == "difference" ? " − " : operation == "sum" ? " + " : "")+" = "+amount}
    }
    static func number(_ raw:String)throws->Int64 {
        guard let n=Int64(raw),n != Int64.min,String(n)==raw else {throw FinanceError.invalid};return n
    }
    static func localResponse(_ facts:[Fact])throws->String {
        String(decoding:try JSONSerialization.data(withJSONObject:["CNFA0001",facts.prefix(20).map{["value",[$0.ref]] as [Any]}]),as:UTF8.self)
    }
    static func parse(_ text:String,facts:[Fact])throws->[Claim] {
        guard let data=text.data(using:.utf8),data.count<=8192,!facts.isEmpty,facts.count<=256 else {throw FinanceError.invalid}
        var table=[String:Fact]()
        for fact in facts {
            guard fact.ref.first=="f",let n=Int(fact.ref.dropFirst()),(1...256).contains(n),fact.ref=="f"+String(n),
                  table[fact.ref]==nil,!fact.field.isEmpty,fact.field.utf8.count<=128,
                  ["CNY","USD","HKD","EUR","JPY"].contains(fact.currency) else {throw FinanceError.invalid}
            _ = try number(fact.amount_minor);table[fact.ref]=fact
        }
        guard let root=try JSONSerialization.jsonObject(with:data) as? [Any],root.count==2,root[0] as? String=="CNFA0001",
              let rows=root[1] as? [[Any]],(1...20).contains(rows.count) else {throw FinanceError.invalid}
        return try rows.map {row in
            guard row.count==2,let op=row[0] as? String,let refs=row[1] as? [String],Set(refs).count==refs.count,
                  (op=="value" && refs.count==1 || op=="sum" && (2...20).contains(refs.count) || op=="difference" && refs.count==2) else {throw FinanceError.invalid}
            let selected=try refs.map {ref -> Fact in guard let fact=table[ref] else {throw FinanceError.invalid};return fact}
            guard Set(selected.map(\.currency)).count==1 else {throw FinanceError.invalid}
            // Up to twenty 19-digit operands fit exactly within Decimal's 38 digits.
            // Apply the existing symmetric Money bound only after the complete sum.
            var total=Decimal(try number(selected[0].amount_minor))
            for fact in selected.dropFirst() {
                let next=Decimal(try number(fact.amount_minor))
                total=op=="difference" ? total-next : total+next
            }
            return Claim(operation:op,currency:selected[0].currency,amount:String(try checked(total)),facts:selected)
        }
    }
}
