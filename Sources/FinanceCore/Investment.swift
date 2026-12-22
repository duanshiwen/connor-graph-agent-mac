import Foundation
import CryptoKit

struct FillSource: Codable, Equatable, Sendable {
    static let header="broker,reference,date,instrument,currency,kind,unit_scale,units,gross_minor,fee_minor,price_minor,fx"
    let original, broker, reference: String
    let line: Int
    let digest: Data

    static func identifier(_ text:String,symbol:Bool=false) -> Bool {
        let allowed=symbol ? "._-:" : "._-"
        guard text.utf8.count <= (symbol ? 64 : 40), let first=text.first,
              first.isASCII && (first.isLetter || first.isNumber) else { return false }
        return text.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || allowed.contains($0)) }
    }

    static func command(_ bytes:Data,original:String,line:Int,journal:Journal,account:String,cash:String,
                        income:String,request:String) throws -> Mutation {
        guard bytes.count<=524288,let text=String(data:bytes,encoding:.utf8) else { throw FinanceError.invalid }
        var rows=text.replacingOccurrences(of:"\r\n",with:"\n").components(separatedBy:"\n")
        if rows.last=="" { rows.removeLast() }
        guard rows.first==header, (2...501).contains(rows.count), (2...rows.count).contains(line)
        else { throw FinanceError.invalid }
        var seen=Set<String>()
        var chosen:Investment?
        func number(_ s:String) throws -> Int64 {
            guard let n=Int64(s),n>=0,String(n)==s else { throw FinanceError.invalid }
            return n
        }
        for i in 1..<rows.count {
            let f=rows[i].components(separatedBy:",")
            guard f.count==12,identifier(f[0]),identifier(f[1]),seen.insert(f[0]+":"+f[1]).inserted,
                  validDate(f[2]),f[2] != "9999-12-31",identifier(f[3],symbol:true),
                  journal.ledger.currency.rawValue==f[4],f[11].isEmpty else { throw FinanceError.invalid }
            let scale=try number(f[6]),units=try number(f[7]),gross=try number(f[8]),fee=try number(f[9])
            guard scale<=18 else { throw FinanceError.invalid }
            let price:Holding.Price?
            let trade:Trade?
            if f[5]=="quote" {
                let value=try number(f[10])
                guard value>0,units==0,gross==0,fee==0 else { throw FinanceError.invalid }
                price=Holding.Price(date:f[2],source:"trade.csv:"+f[0]+":"+f[1],minor:value,confirmedPrior:false)
                trade=nil
            } else {
                guard f[10].isEmpty,let action=Trade.Kind(rawValue:f[5]),
                      action == .dividend ? units==0 : units>0,
                      action == .buy ? (gross>0 && gross<=Int64.max-fee) : gross>fee else { throw FinanceError.invalid }
                price=nil
                trade=Trade(id:request,date:f[2],kind:action,units:f[7],gross:f[8],fee:f[9])
            }
            if i+1==line {
                let key=HoldingKey(account:account,instrument:f[3],currency:journal.ledger.currency)
                let parent=journal.history.values.filter { $0.command.investment?.key==key }
                    .max { ($0.sequence ?? 0)<($1.sequence ?? 0) }?.id
                let proof=FillSource(original:original,broker:f[0],reference:f[1],line:line,digest:Data(SHA256.hash(data:bytes)))
                chosen=Investment(key:key,scale:Int(scale),cash:cash,income:income,trade:trade,quote:price,parent:parent,source:proof)
            }
        }
        guard let chosen else { throw FinanceError.invalid }
        return try journal.investmentMutation(chosen,request:request)
    }
}

struct Investment: Codable, Equatable, Sendable {
    let key: HoldingKey
    let scale: Int
    let cash, income: String
    let trade: Trade?
    let quote: Holding.Price?
    let parent: String?
    var source: FillSource? = nil
}

extension Journal {
    func verifyFillDocuments(_ originals:[String:Data]) throws {
        var digests=[String:Data]()
        for side in transferFiles {
            guard let bytes=originals[side.original] else { continue }
            if digests[side.original]==nil { digests[side.original]=Data(SHA256.hash(data:bytes)) }
            guard digests[side.original]==side.digest else { throw FinanceError.corrupt }
        }
        for item in investments {
            guard let proof=item.source, let bytes=originals[proof.original] else { continue }
            if digests[proof.original]==nil { digests[proof.original]=Data(SHA256.hash(data:bytes)) }
            guard digests[proof.original]==proof.digest else { throw FinanceError.corrupt }
        }
    }

    var investments: [Investment] {
        history.values.filter { $0.command.investment != nil }
            .sorted { ($0.sequence ?? 0) < ($1.sequence ?? 0) }.compactMap { $0.command.investment }
    }

    func investedHoldings(through day: String) -> [Holding] {
        let grouped = Dictionary(grouping: investments, by: \.key)
        return grouped.compactMap { (key, rows) -> Holding? in
            let trades = rows.compactMap(\.trade).filter { $0.date <= day }
            guard !trades.isEmpty, let first = rows.first else { return nil }
            let quote = rows.compactMap(\.quote).filter { $0.date <= day }.last
            return Holding(key: key, unitScale: first.scale, events: trades, price: quote)
        }.sorted { ($0.key.account, $0.key.instrument) < ($1.key.account, $1.key.instrument) }
    }

    func investmentMutation(_ item: Investment, request: String) throws -> Mutation {
        if let source=item.source {
            guard UUID(uuidString:source.original)?.uuidString.lowercased()==source.original,
                  FillSource.identifier(source.broker),FillSource.identifier(source.reference),
                  (2...501).contains(source.line),source.digest.count==32,
                  !investments.contains(where: { $0.source?.broker==source.broker && $0.source?.reference==source.reference })
            else { throw FinanceError.invalid }
        }
        let key = item.key
        let prior = history.values.filter { $0.command.investment?.key == key }
            .max { ($0.sequence ?? 0) < ($1.sequence ?? 0) }
        guard key.currency == ledger.currency, ledger.accounts[key.account] == .asset,
              !liquid.contains(key.account), !unknown.contains(key.account),
              ledger.accounts[item.cash] == .asset, item.cash != key.account,
              !investments.contains(where: { $0.key.account == item.cash || $0.cash == key.account }),
              ledger.accounts[item.income] == .income,
              archived.isDisjoint(with: [key.account, item.cash, item.income]),
              !key.instrument.isEmpty, key.instrument.utf8.count <= 128,
              key.instrument == key.instrument.trimmingCharacters(in: .whitespacesAndNewlines),
              key.instrument.rangeOfCharacter(from: .controlCharacters) == nil,
              item.parent == prior?.id, (item.trade != nil) != (item.quote != nil),
              (0...18).contains(item.scale) else { throw FinanceError.invalid }
        let rows = investments.filter { $0.key == key }
        guard rows.allSatisfy({ $0.scale == item.scale }) else { throw FinanceError.stale }
        var changes = [Revision]()
        if let trade = item.trade {
            let trades = rows.compactMap(\.trade)
            guard trade.id == request, trade.date >= (trades.last?.date ?? "0001-01-01"),
                  heads[trade.id] == nil else { throw FinanceError.stale }
            func value(_ events: [Trade]) throws -> HoldingValue {
                try Holding(key: key, unitScale: item.scale, events: events, price: nil).project(through: trade.date)
            }
            let old = try value(trades), new = try value(trades + [trade])
            guard trade.kind != .dividend || old.units > 0 else { throw FinanceError.invalid }
            let gain = try checked(Decimal(new.realized) - Decimal(old.realized)
                                   + Decimal(new.dividends) - Decimal(old.dividends))
            let basis = new.cost - old.cost
            let cash = try checked(Decimal(gain) - Decimal(basis))
            var lines = [Entry]()
            if cash != 0 { lines.append(try Entry(item.cash, cash)) }
            if basis != 0 { lines.append(try Entry(key.account, basis)) }
            if gain != 0 { lines.append(try Entry(item.income, -gain)) }
            let posting = Posting(id: trade.id, business_date: trade.date, entries: lines)
            try posting.validate(ledger.accounts)
            changes.append(Revision(txID: trade.id, parent: nil, replacement: posting))
        } else if let quote = item.quote {
            guard quote.source.utf8.count <= 160, !quote.source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  quote.date >= (rows.compactMap(\.quote).last?.date ?? "0001-01-01"),
                  quote.date < "9999-12-31" else { throw FinanceError.invalid }
            let holding = Holding(key: key, unitScale: item.scale, events: rows.compactMap(\.trade), price: quote)
            guard try holding.project(through: quote.date).units > 0 else { throw FinanceError.invalid }
        }
        return Mutation(requestID: request, bookID: bookID, currency: ledger.currency, changes: changes, investment: item)
    }
}
