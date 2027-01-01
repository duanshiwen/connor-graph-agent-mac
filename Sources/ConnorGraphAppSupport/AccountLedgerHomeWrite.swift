import Foundation

typealias HomeRow = [String: ConnorJSONValue]
func ledgerHomeField(_ row: HomeRow?, _ key: String) -> String {
    row.map { AccountLedgerContract.text($0,key) } ?? ""
}
func ledgerHomeEntries(_ row: HomeRow) -> [HomeRow] {
    guard case .array(let list)? = row["entries"] else { return [] }
    return list.compactMap { if case .object(let entry) = $0 { return entry }; return nil }
}

struct HomeLocalState: Codable, Equatable {
    var lines:[HomeLine] = []
    var input = ""
    var request = UUID().uuidString
    var date = ""
    var receipt:[HomeRow] = []
    var questions:[String] = []
    var masked = false
}
struct HomeLine: Identifiable, Sendable, Equatable, Codable {
    var id = UUID()
    var label = ""
    var amount = ""
    var account = ""
    var category = ""
}

enum LedgerHomeWrite {
    static func apply(service:AccountLedgerService, stamp:String, current:String, date:String,
                      request:String, tz:String, unit:String, lines:[HomeLine], prior:[HomeRow] = [],
                      known:[HomeRow] = [], allowed:Bool = false, undo:Bool = false) throws -> (String,[HomeRow]) {
        guard undo ? !prior.isEmpty : (1...12).contains(lines.count) else {
            throw AccountLedgerError.invalid("请核对笔数。")
        }
        return try service.store.inContext(expected:stamp) {
            try service.store.transaction {
                if undo {
                    for tx in prior {
                        guard ledgerHomeField(tx,"bookId") == current,
                              let latest = try service.store.get(collection:"finance_transactions",id:ledgerHomeField(tx,"id")),
                              ledgerHomeField(latest,"revisionId") == ledgerHomeField(tx,"revisionId"),
                              ledgerHomeField(latest,"kind") == "expense",latest["voided"] != .bool(true)
                        else { throw AccountLedgerError.invalid("流水已变化，请核对后再操作。") }
                        try service.void(id:ledgerHomeField(tx,"id"),expectedRevision:ledgerHomeField(tx,"revisionId"),requestID:UUID().uuidString)
                    }
                    var local = try service.store.readHome(current,stamp:stamp)
                    local.receipt = []
                    try service.store.saveHome(local,book:current,stamp:stamp)
                    return (current,[])
                }
                var id = current
                if id.isEmpty {
                    let root = try service.createBook(name:"个人账本",currency:"CNY",timeZone:tz,requestID:request)
                    id = ledgerHomeField(root,"id")
                }
                guard let root = try service.store.get(collection:"finance_books",id:id),root["archived"] != .bool(true)
                else { throw AccountLedgerError.invalid("账本已变化，请重新选择。") }
                guard try service.store.dialogueReceipt(requestID:request+"_"+String(lines.count)) == nil
                else { throw AccountLedgerError.invalid("原提交笔数已变化，请核对流水。") }
                let saved = try lines.indices.compactMap { index in
                    try service.store.dialogueReceipt(requestID:request+"_"+String(index))
                }
                if !saved.isEmpty {
                    guard saved.count == lines.count, saved.allSatisfy({ ledgerHomeField($0,"bookId") == id && ledgerHomeField($0,"kind") == "expense" })
                    else { throw AccountLedgerError.invalid("回执不完整，请核对流水。") }
                    for (index,tx) in saved.enumerated() {
                        let line = lines[index]
                        let amount = try AccountLedgerContract.parseAmount(line.amount,currency:unit)
                        let from = current.isEmpty ? id+"_cash" : line.account
                        let to = current.isEmpty ? id+"_expense" : line.category
                        let entries = ledgerHomeEntries(tx)
                        guard ledgerHomeField(tx,"note") == line.label, ledgerHomeField(tx,"businessDate") == date,
                              entries.count == 2,
                              entries.contains(where:{ ledgerHomeField($0,"accountId") == from && ledgerHomeField($0,"amountMinor") == "-"+amount }),
                              entries.contains(where:{ ledgerHomeField($0,"accountId") == to && ledgerHomeField($0,"amountMinor") == amount }),
                              try service.store.get(collection:"finance_transactions",id:ledgerHomeField(tx,"id")) == tx
                        else { throw AccountLedgerError.invalid("原提交已变化，请核对流水。") }
                    }
                    return (id,saved)
                }
                let amounts = try Set(lines.map { try AccountLedgerContract.parseAmount($0.amount,currency:unit) })
                let similar = try service.store.list(collection:"finance_transactions",bookID:id).filter { row in
                    row["voided"] != .bool(true) && ledgerHomeField(row,"businessDate") == date && ledgerHomeField(row,"kind") == "expense" &&
                    ledgerHomeEntries(row).contains { amounts.contains(ledgerHomeField($0,"amountMinor")) }
                }
                let expected = allowed ? known : []
                guard similar.count == expected.count, similar.allSatisfy({ expected.contains($0) }) else {
                    throw AccountLedgerError.invalid("同日同金额流水已变化，请重新核对。")
                }
                var receipts:[HomeRow] = []
                for (i,line) in lines.enumerated() {
                    let tx = try service.record(bookID:id,kind:"expense",amount:line.amount,from:current.isEmpty ? id+"_cash" : line.account,to:current.isEmpty ? id+"_expense" : line.category,date:date,note:line.label,requestID:request+"_"+String(i))
                    receipts.append(tx)
                }
                var local = try service.store.readHome(current,stamp:stamp)
                local.lines = []
                local.input = ""
                local.receipt = receipts
                local.request = UUID().uuidString
                if current.isEmpty { try service.store.saveHome(HomeLocalState(),book:"",stamp:stamp) }
                try service.store.saveHome(local,book:id,stamp:stamp)
                return (id,receipts)
            }
        }
    }
}
