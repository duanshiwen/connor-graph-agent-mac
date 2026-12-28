import Foundation
import CryptoKit

/// Ordinary plan metadata and read-only integer net-expense projection. No financial postings.
enum AccountLedgerBudget {
    typealias Record = [String: ConnorJSONValue]
    struct Snapshot { let book: Record; let plan: Record; let accounts: [Record]; let transactions: [Record]; let batches: [Record]; let sources: [Record]; let conflicts: [Record] }
    private static let fields = ["schemaVersion","id","bookId","revisionId","parentRevisionId","kind","budgetVersion","creationKey","budgetRevisionId","name","currency","categoryId","fromDate","toExclusive","limitMinor","rolloverPolicy","archived"]
    private static func text(_ v: Record?,_ key: String) -> String { v.map { AccountLedgerContract.text($0,key) } ?? "" }
    private static func require(_ value: Bool) throws { guard value else { throw AccountLedgerError.invalid("预算的字段、期间或金额无效。") } }
    private static func id(_ s: String) -> Bool { !s.isEmpty && s.utf8.count <= 128 && s.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 95 || $0 == 45 } }
    private static func hex(_ s: String) -> Bool { s.utf8.count == 64 && s.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) } }
    static func isBudget(collection: String,value: Record?) -> Bool { guard collection == "finance_plans", let value else { return false }; return text(value,"kind") == "budget" || text(value,"id").hasPrefix("budget_") || value["budgetVersion"] != nil }
    static func validate(collection: String,value v: Record) throws {
        guard isBudget(collection: collection,value: v) else { return }
        let total = v["budgetVersion"] == .number(2); let fields = total ? Self.fields + ["scope"] : Self.fields
        try require(v.allSatisfy { fields.contains($0.key) && $0.value != .null } && fields.filter { $0 != "parentRevisionId" }.allSatisfy { v[$0] != nil } && v["schemaVersion"] == .number(2) && v["budgetVersion"] == .number(total ? 2 : 1)); try require(!total || text(v,"scope") == "total" && text(v,"categoryId").isEmpty)
        try require(fields.filter { !["schemaVersion","budgetVersion","archived","parentRevisionId"].contains($0) }.allSatisfy { if case .string? = v[$0] { return true }; return false }); guard case .bool? = v["archived"] else { throw AccountLedgerError.invalid("预算归档状态须为布尔值。") }
        let creation = text(v,"creationKey"); try require(hex(creation)); let suffix = String(creation.prefix(24)); try require(text(v,"kind") == "budget" && text(v,"id") == "budget_" + suffix && text(v,"budgetRevisionId") == "rev_budget_" + suffix && ["id","bookId","revisionId"].allSatisfy { id(text(v,$0)) })
        try require(total || id(text(v,"categoryId")))
        if let parent = v["parentRevisionId"] { guard case let .string(p) = parent, id(p), p != text(v,"revisionId") else { throw AccountLedgerError.invalid("预算父版本无效。") } }; try require(text(v,"revisionId") == text(v,"budgetRevisionId") ? v["parentRevisionId"] == nil : v["parentRevisionId"] != nil)
        let name = text(v,"name"); try require((1...512).contains(name.utf8.count) && name.utf8.contains { $0 != 32 } && !name.utf8.contains { $0 < 32 || $0 == 127 } && ["CNY","USD","HKD","EUR","JPY"].contains(text(v,"currency")) && text(v,"rolloverPolicy") == "none")
        let from = text(v,"fromDate"); let to = text(v,"toExclusive"); let ceiling = try AccountLedgerContract.minor(text(v,"limitMinor")); let encoded = try JSONEncoder().encode(v); try require(AccountLedgerCSVMapping.validDate(from) && (AccountLedgerCSVMapping.validDate(to) || to == "10000-01-01") && (to == "10000-01-01" || from < to) && ceiling >= 0 && encoded.count <= 512 * 1024)
    }
    static func build(book: String,name: String,currency: String,category: String,from: String,to: String,limit: String,request: String) throws -> Record {
        try require(!request.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && request.utf16.count <= 128 && !request.contains("\0")); let creation = SHA256.hash(data: Data(request.utf8)).map { String(format: "%02x",$0) }.joined(); let h = String(creation.prefix(24)); var v: Record = ["schemaVersion": .number(2),"id": .string("budget_" + h),"bookId": .string(book),"revisionId": .string("rev_budget_" + h),"kind": .string("budget"),"budgetVersion": .number(category.isEmpty ? 2 : 1),"creationKey": .string(creation),"budgetRevisionId": .string("rev_budget_" + h),"name": .string(name),"currency": .string(currency),"categoryId": .string(category),"fromDate": .string(from),"toExclusive": .string(to),"limitMinor": .string(limit),"rolloverPolicy": .string("none"),"archived": .bool(false)]; if category.isEmpty { v["scope"] = .string("total") }; try validate(collection: "finance_plans",value: v); return v
    }
    static func checkWrite(collection: String,value v: Record,old: Record?) throws {
        guard isBudget(collection: collection,value: v) || isBudget(collection: collection,value: old) else { return }; try validate(collection: collection,value: v)
        guard let old else { try require(text(v,"revisionId") == text(v,"budgetRevisionId") && v["parentRevisionId"] == nil); return }; try require(isBudget(collection: collection,value: old) && ["id","bookId","kind","budgetVersion","scope","creationKey","budgetRevisionId"].allSatisfy { v[$0] == old[$0] })
    }
    private static func canonical(_ digits: String) -> String { let value = String(digits.drop { $0 == "0" }); return value.isEmpty ? "0" : value }
    private static func compareUnsigned(_ a: String,_ b: String) -> Int { if a.utf8.count != b.utf8.count { return a.utf8.count < b.utf8.count ? -1 : 1 }; return a == b ? 0 : a < b ? -1 : 1 }
    private static func addUnsigned(_ a: String,_ b: String) -> String {
        let av = Array(a.utf8); let bv = Array(b.utf8); var i = av.count - 1; var j = bv.count - 1; var carry = 0; var output: [UInt8] = []
        while i >= 0 || j >= 0 || carry > 0 { let n = (i >= 0 ? Int(av[i]) - 48 : 0) + (j >= 0 ? Int(bv[j]) - 48 : 0) + carry; output.append(UInt8(n % 10 + 48)); carry = n / 10; i -= 1; j -= 1 }; return String(decoding: output.reversed(),as: UTF8.self)
    }
    private static func subtractUnsigned(_ a: String,_ b: String) -> String {
        let av = Array(a.utf8); let bv = Array(b.utf8); var i = av.count - 1; var j = bv.count - 1; var borrow = 0; var output: [UInt8] = []
        while i >= 0 { var n = Int(av[i]) - 48 - borrow - (j >= 0 ? Int(bv[j]) - 48 : 0); borrow = n < 0 ? 1 : 0; if n < 0 { n += 10 }; output.append(UInt8(n + 48)); i -= 1; j -= 1 }; return canonical(String(decoding: output.reversed(),as: UTF8.self))
    }
    static func negative(_ value: String) -> String { value == "0" ? "0" : value.hasPrefix("-") ? String(value.dropFirst()) : "-" + value }
    static func add(_ a: String,_ b: String) -> String {
        let an = a.hasPrefix("-"); let bn = b.hasPrefix("-"); let av = an ? String(a.dropFirst()) : a; let bv = bn ? String(b.dropFirst()) : b
        if an == bn { let result = addUnsigned(av,bv); return an && result != "0" ? "-" + result : result }; let compared = compareUnsigned(av,bv); if compared == 0 { return "0" }; let result = compared > 0 ? subtractUnsigned(av,bv) : subtractUnsigned(bv,av); return (compared > 0 ? an : bn) ? "-" + result : result
    }
    static func usage(_ value: String,_ ceiling: String) -> String {
        let isNegative = value.hasPrefix("-"); let numerator = canonical((isNegative ? String(value.dropFirst()) : value) + "0000"); var remainder = "0"; var output = ""
        for digit in numerator.utf8 { remainder = canonical((remainder == "0" ? "" : remainder) + String(decoding: [digit],as: UTF8.self)); var n = 0; while compareUnsigned(remainder,ceiling) >= 0 { remainder = subtractUnsigned(remainder,ceiling); n += 1 }; output += String(n) }; let result = canonical(output); return isNegative && result != "0" ? "-" + result : result
    }
    private static func entries(_ v: Record) -> [Record] { guard case let .array(values)? = v["entries"] else { return [] }; return values.compactMap { if case let .object(row) = $0 { return row }; return nil } }
    static func preview(_ s: Snapshot,offset: Int = 0,limit: Int = 100) throws -> Record {
        try require((0...100000).contains(offset) && (1...200).contains(limit) && isBudget(collection: "finance_plans",value: s.plan)); try AccountLedgerContract.validate(collection: "finance_books",value: s.book); try validate(collection: "finance_plans",value: s.plan); let book = text(s.book,"id"); try require(text(s.plan,"bookId") == book)
        let accounts = s.accounts.filter { text($0,"bookId") == book }; let transactions = s.transactions.filter { text($0,"bookId") == book }; let actual = s.conflicts.filter { $0["dependencyOnly"] != .bool(true) && $0["admissionOnly"] != .bool(true) }; var blocks = Set<String>()
        func dispute(_ c: String,_ id: String) -> Bool { actual.contains { text($0,"collection") == c && text($0,"id") == id } }
        if dispute("finance_books",book) { blocks.insert("book_conflict") }; if dispute("finance_plans",text(s.plan,"id")) { blocks.insert("budget_conflict") }; if text(s.plan,"currency") != text(s.book,"currency") { blocks.insert("currency_mismatch") }; let total = text(s.plan,"scope") == "total"; let expenseIDs = Set(accounts.filter { text($0,"accountType") == "expense" }.map { text($0,"id") }); let category = accounts.first { text($0,"id") == text(s.plan,"categoryId") }; if !total && (category == nil || text(category,"accountType") != "expense") { blocks.insert("category_unavailable") }; if total ? actual.contains(where: { text($0,"collection") == "finance_accounts" }) : dispute("finance_accounts",text(s.plan,"categoryId")) { blocks.insert("category_conflict") }
        var facts = actual
        if transactions.contains(where: { AccountLedgerCSVBatch.isImported($0) || AccountLedgerCSVWithdrawal.isReversal($0) }) { let derived = try AccountLedgerCSVWithdrawalAdmission.facts(book: book,accounts: accounts,transactions: transactions,batches: s.batches.filter { text($0,"bookId") == book },sources: s.sources.filter { text($0,"bookId") == book },actual: actual); facts.append(contentsOf: derived) }
        let pending = try AccountLedgerProjection.pending(book: book,accounts: accounts,transactions: transactions,conflicts: facts); let inactive = AccountLedgerCSVWithdrawalAdmission.inactive(facts); let pendingCount = pending.subtracting(inactive).count; let available = blocks.isEmpty; var used = "0"; var rows: [Record] = []
        if available { for tx in transactions { if pending.contains(text(tx,"id")) || tx["voided"] == .bool(true) || text(tx,"businessDate") < text(s.plan,"fromDate") || text(s.plan,"toExclusive") != "10000-01-01" && text(tx,"businessDate") >= text(s.plan,"toExclusive") { continue }; var contribution = "0"; for entry in entries(tx) where total ? expenseIDs.contains(text(entry,"accountId")) : text(entry,"accountId") == text(s.plan,"categoryId") { _ = try AccountLedgerContract.minor(text(entry,"amountMinor")); contribution = add(contribution,text(entry,"amountMinor")) }; if contribution == "0" { continue }; used = add(used,contribution); rows.append(["transactionId": .string(text(tx,"id")),"revisionId": .string(text(tx,"revisionId")),"businessDate": .string(text(tx,"businessDate")),"kind": .string(text(tx,"kind")),"note": .string(text(tx,"note")),"netExpenseMinor": .string(contribution)]) } }
        rows.sort { text($0,"businessDate") == text($1,"businessDate") ? text($0,"transactionId") < text($1,"transactionId") : text($0,"businessDate") < text($1,"businessDate") }; let ceiling = text(s.plan,"limitMinor"); let remaining = add(ceiling,negative(used)); let over = add(used,negative(ceiling))
        return ["state": .string("budget_preview"),"bookId": .string(book),"currency": .string(text(s.book,"currency")),"plan": .object(s.plan),"category": category.map(ConnorJSONValue.object) ?? .null,"calculationAvailable": .bool(available),"recordedAmountsComplete": .bool(available && pendingCount == 0),"sourceCoverage": .string("recorded_transactions"),"limitMinor": .string(ceiling),"usedMinor": available ? .string(used) : .null,"remainingMinor": available ? .string(remaining) : .null,"overspentMinor": available ? .string(over.hasPrefix("-") ? "0" : over) : .null,"usageBasisPoints": available && ceiling != "0" ? .string(usage(used,ceiling)) : .null,"pendingTransactionCount": .number(Double(pendingCount)),"totalContributionCount": .number(Double(rows.count)),"offset": .number(Double(offset)),"limit": .number(Double(limit)),"hasMore": .bool(offset + limit < rows.count),"rows": .array(rows.dropFirst(offset).prefix(limit).map(ConnorJSONValue.object)),"blockingReasons": .array(blocks.sorted().map(ConnorJSONValue.string)),"postedTransactionCount": .number(0)]
    }
}
