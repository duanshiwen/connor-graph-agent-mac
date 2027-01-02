import Foundation

typealias HomeRow = [String: ConnorJSONValue]
func ledgerHomeField(_ row: HomeRow?, _ key: String) -> String {
    row.map { AccountLedgerContract.text($0,key) } ?? ""
}
func ledgerHomeEntries(_ row: HomeRow) -> [HomeRow] {
    guard case .array(let list)? = row["entries"] else { return [] }
    return list.compactMap { if case .object(let entry) = $0 { return entry }; return nil }
}

// Legacy lines, request IDs and unsent input are intentionally ignored on decode.
struct HomeLocalState: Codable, Equatable {
    var receipt:[HomeRow] = []
    var questions:[String] = []
    var masked = false
}
struct HomeLine: Sendable, Equatable {
    let businessDate: String
    var label = ""
    var amount = ""
    var account = ""
    var category = ""
    var suggestedCategory: String?

    static let standardCategories = ["餐饮","交通","购物","日用","居住","医疗","娱乐","教育","旅行","通讯","运动","人情","宠物","育儿","其他支出"]
}

enum LedgerHomeWrite {
    static func update(service: AccountLedgerService, stamp: String, book: String,
                       command: LedgerHomeCommand, recent: [HomeRow], funding: [HomeRow]) throws -> (HomeRow,[HomeRow]) {
        guard command.action == .update, let index = command.index, recent.indices.contains(index),
              let note = command.note, !note.isEmpty else { throw AccountLedgerError.invalid("模型未指定有效的修改目标。") }
        let original = recent[index]
        let id = ledgerHomeField(original,"id")
        return try service.store.inContext(expected:stamp) {
            try service.store.transaction {
                guard ledgerHomeField(original,"bookId") == book, ledgerHomeField(original,"kind") == "expense",
                      original["voided"] != .bool(true),
                      try service.store.get(collection:"finance_transactions",id:id) == original
                else { throw AccountLedgerError.invalid("流水已变化，请重试。") }
                var row = original
                row["note"] = .string(note)
                if let name = command.account {
                    let matches = funding.filter { ledgerHomeField($0,"name") == name }
                    var entries = ledgerHomeEntries(row)
                    guard matches.count == 1, let account = matches.first,
                          ledgerHomeField(account,"bookId") == book, account["archived"] != .bool(true),
                          ["asset","liability"].contains(ledgerHomeField(account,"accountType")),
                          ledgerHomeField(account,"openingDate") <= ledgerHomeField(original,"businessDate"),
                          try service.store.get(collection:"finance_accounts",id:ledgerHomeField(account,"id")) == account,
                          entries.count == 2, let debit = entries.firstIndex(where:{ ledgerHomeField($0,"amountMinor").hasPrefix("-") })
                    else { throw AccountLedgerError.invalid("付款账户已变化或不唯一，未修改。") }
                    entries[debit]["accountId"] = account["id"]
                    row["entries"] = .array(entries.map { .object($0) })
                }
                let request = UUID().uuidString
                row["parentRevisionId"] = original["revisionId"]
                row["revisionId"] = .string("rev_" + request.replacingOccurrences(of:"-",with:"").lowercased().prefix(24))
                try service.store.save(collection:"finance_transactions",value:row,requestID:request)
                var local = try service.store.readHome(book,stamp:stamp)
                if local.receipt.contains(where:{ ledgerHomeField($0,"id") == id }) {
                    local.receipt = []
                    try service.store.saveHome(local,book:book,stamp:stamp)
                }
                return (row,local.receipt)
            }
        }
    }

    static func apply(service:AccountLedgerService, stamp:String, current:String, date:String,
                      request:String, tz:String, unit:String, lines:[HomeLine], prior:[HomeRow] = [],
                      undo:Bool = false) throws -> (String,[HomeRow]) {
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
                guard lines.allSatisfy({ AccountLedgerReconciliation.validDate($0.businessDate) && $0.businessDate <= date }) else {
                    throw AccountLedgerError.invalid("模型返回了无效或未来的消费日期，未入账。")
                }
                var id = current
                if id.isEmpty {
                    let root = try service.createBook(name:"个人账本",currency:"CNY",timeZone:tz,requestID:request)
                    id = ledgerHomeField(root,"id")
                }
                guard let root = try service.store.get(collection:"finance_books",id:id),root["archived"] != .bool(true)
                else { throw AccountLedgerError.invalid("账本已变化，请重新选择。") }
                // Resolve names inside the posting transaction so failures roll back new categories too.
                var lines = lines
                for index in lines.indices {
                    if lines[index].category.isEmpty { lines[index].category = id + "_expense" }
                    guard let name = lines[index].suggestedCategory, name != "其他支出" else { continue }
                    let matches = try service.store.list(collection:"finance_accounts",bookID:id).filter {
                        ledgerHomeField($0,"accountType") == "expense" && ledgerHomeField($0,"name") == name
                    }
                    if matches.count == 1, let existing = matches.first, existing["archived"] != .bool(true) {
                        lines[index].category = ledgerHomeField(existing,"id")
                    } else if matches.isEmpty && HomeLine.standardCategories.contains(name) {
                        let created = try service.createCategory(bookID:id,name:name,categoryType:"expense",requestID:request+"_category_"+String(index))
                        lines[index].category = ledgerHomeField(created,"id")
                    } else {
                        throw AccountLedgerError.invalid("分类已变更，请重新选择。")
                    }
                }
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
                        let to = line.category
                        let entries = ledgerHomeEntries(tx)
                        guard ledgerHomeField(tx,"note") == line.label, ledgerHomeField(tx,"businessDate") == line.businessDate,
                              entries.count == 2,
                              entries.contains(where:{ ledgerHomeField($0,"accountId") == from && ledgerHomeField($0,"amountMinor") == "-"+amount }),
                              entries.contains(where:{ ledgerHomeField($0,"accountId") == to && ledgerHomeField($0,"amountMinor") == amount }),
                              try service.store.get(collection:"finance_transactions",id:ledgerHomeField(tx,"id")) == tx
                        else { throw AccountLedgerError.invalid("原提交已变化，请核对流水。") }
                    }
                    return (id,saved)
                }
                var receipts:[HomeRow] = []
                for (i,line) in lines.enumerated() {
                    let tx = try service.record(bookID:id,kind:"expense",amount:line.amount,from:current.isEmpty ? id+"_cash" : line.account,to:line.category,date:line.businessDate,note:line.label,requestID:request+"_"+String(i))
                    receipts.append(tx)
                }
                var local = try service.store.readHome(current,stamp:stamp)
                local.receipt = receipts
                if current.isEmpty { try service.store.saveHome(HomeLocalState(),book:"",stamp:stamp) }
                try service.store.saveHome(local,book:id,stamp:stamp)
                return (id,receipts)
            }
        }
    }
}
