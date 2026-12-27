import Foundation

enum AccountLedgerBusinessRules {
    static func canDiscardOpening(_ value: [String: ConnorJSONValue], accounts: [[String: ConnorJSONValue]], includeVoided: Bool = false) -> Bool {
        let book = text(value,"bookId"); let id = text(value,"id")
        guard text(value,"kind") == "opening", includeVoided || value["voided"] != .bool(true), let entries = try? entries(value), entries.count == 2, !accounts.contains(where: { text($0,"openingTransactionId") == id }) else { return false }
        let funding = entries.filter { text($0,"accountId") != book + "_opening" }; guard funding.count == 1 else { return false }
        return accounts.contains { text($0,"id") == book + "_opening" && text($0,"bookId") == book && text($0,"accountType") == "equity" } && accounts.contains { text($0,"id") == text(funding[0],"accountId") && text($0,"bookId") == book && ["asset","liability"].contains(text($0,"accountType")) && text($0,"id") != book + "_receivable" && $0["openingKnown"] == .bool(true) }
    }
    static func validateOpeningDiscardContext(_ value: [String: ConnorJSONValue], conflicts: [[String: ConnorJSONValue]]) throws {
        if text(value,"kind") == "opening", value["voided"] == .bool(true), conflicts.contains(where: { ["finance_books","finance_accounts"].contains(text($0,"collection")) }) { throw AccountLedgerError.invalid("请先核对账本和账户版本，再处置期初候选。") }
    }
    private static func unchangedOpening(_ value: [String: ConnorJSONValue], _ prior: [String: ConnorJSONValue]) -> Bool {
        var before = prior; var after = value
        for key in ["revisionId","parentRevisionId","voided"] { before.removeValue(forKey: key); after.removeValue(forKey: key) }
        return before == after
    }
    private static func text(_ value: [String: ConnorJSONValue], _ key: String) -> String { AccountLedgerContract.text(value,key) }
    static func validateAccount(_ value: [String: ConnorJSONValue], old: [String: ConnorJSONValue], transactions: [[String: ConnorJSONValue]]) throws {
        guard text(value,"bookId") == text(old,"bookId"), text(value,"accountType") == text(old,"accountType") else { throw AccountLedgerError.invalid("不能更换账户所属账本或类型。") }
        if ["openingKnown","openingDate","openingMinor","openingTransactionId"].allSatisfy({ value[$0] == old[$0] }) { return }
        guard old["openingKnown"] != .bool(true), value["openingKnown"] == .bool(true), ["asset","liability"].contains(text(value,"accountType")), text(value,"id") != text(value,"bookId") + "_receivable" else { throw AccountLedgerError.invalid("已确认期初不能改写，请通过余额调整处理。") }
        let date = text(value,"openingDate"); guard AccountLedgerReconciliation.validDate(date) else { throw AccountLedgerError.invalid("账户开通日期无效。") }; _ = try AccountLedgerContract.minor(text(value,"openingMinor"))
        for tx in transactions where text(tx,"businessDate") < date { if try entries(tx).contains(where: { text($0,"accountId") == text(value,"id") }) { throw AccountLedgerError.invalid("期初日期不能晚于已有流水，请核对账户开始日期。") } }
    }
    static func hasOpening(_ a: [String: ConnorJSONValue]) throws -> Bool { guard a["openingKnown"] == .bool(true), !text(a,"openingMinor").isEmpty else { return false }; return try AccountLedgerContract.minor(text(a,"openingMinor")) != 0 }
    static func openingMatches(_ a: [String: ConnorJSONValue], _ tx: [String: ConnorJSONValue]) throws -> Bool {
        guard try hasOpening(a), text(a,"openingTransactionId") == text(tx,"id"), text(tx,"kind") == "opening", tx["voided"] != .bool(true), text(tx,"bookId") == text(a,"bookId"), text(tx,"businessDate") == text(a,"openingDate") else { return false }
        let entries = try entries(tx); guard entries.count == 2 else { return false }
        let opening = try AccountLedgerContract.minor(text(a,"openingMinor")); let n = text(a,"accountType") == "liability" ? -opening : opening
        return entries.contains { text($0,"accountId") == text(a,"id") && text($0,"amountMinor") == NSDecimalNumber(decimal: n).stringValue } && entries.contains { text($0,"accountId") == text(a,"bookId") + "_opening" && text($0,"amountMinor") == NSDecimalNumber(decimal: -n).stringValue }
    }
    static func entries(_ value: [String: ConnorJSONValue]) throws -> [[String: ConnorJSONValue]] {
        guard case .array(let values)? = value["entries"] else { throw AccountLedgerError.invalid("缺少分录。") }
        return try values.map { guard case .object(let entry) = $0 else { throw AccountLedgerError.invalid("分录无效。") }; return entry }
    }
    static func positive(_ value: [String: ConnorJSONValue]) throws -> Decimal {
        var total = Decimal.zero; for entry in try entries(value) { total += max(0,try AccountLedgerContract.minor(text(entry,"amountMinor"))) }; return total
    }
    static func basis(_ value: [String: ConnorJSONValue]) throws -> String {
        let pairs = try entries(value).map { [text($0,"accountId"),text($0,"amountMinor")] }.sorted { ($0[0],$0[1]) < ($1[0],$1[1]) }
        let root = ConnorJSONValue.array([.string(text(value,"kind")),.string(text(value,"businessDate")),.array(pairs.map { .array($0.map(ConnorJSONValue.string)) })])
        return String(decoding: try JSONEncoder().encode(root),as: UTF8.self)
    }
    static func entryAllowed(kind: String, type: String, positive: Bool, account: String, book: String) -> Bool {
        let funds = ["asset","liability"].contains(type) && account != book + "_receivable"
        switch kind {
        case "expense": return positive ? type == "expense" : funds
        case "income": return positive ? funds : type == "income"
        case "refund": return positive ? funds : type == "expense"
        case "transfer": return funds
        case "repayment": return positive ? type == "liability" : type == "asset" && funds
        case "claim": return positive ? account == book + "_receivable" : funds
        case "opening": return funds || account == book + "_opening"
        case "adjustment": return funds || type == "equity" && account == book + "_adjustment"
        default: return false
        }
    }
    static func validate(_ value: [String: ConnorJSONValue], accounts: [[String: ConnorJSONValue]], transactions: [[String: ConnorJSONValue]]) throws {
        let book = text(value,"bookId"); let id = text(value,"id"); let kind = text(value,"kind"); let date = text(value,"businessDate")
        let map = Dictionary(uniqueKeysWithValues: accounts.filter { text($0,"bookId") == book }.map { (text($0,"id"),$0) })
        let prior = transactions.first { text($0,"id") == id }
        let linked = transactions.contains { text($0,"originalTransactionId") == id && $0["voided"] != .bool(true) }
        let voided = value["voided"] == .bool(true)
        if let prior, text(prior,"kind") == "adjustment" { guard kind == "adjustment", voided, AccountLedgerAdjustment.samePayload(value,prior) else { throw AccountLedgerError.invalid("余额调整保留原依据；后续变化请新建调整，候选请使用专用处置。") }; return }
        if kind == "adjustment" { guard prior == nil else { throw AccountLedgerError.invalid("普通流水不能改为余额调整。") }; try AccountLedgerAdjustment.validateShape(value) }
        if linked && (voided || prior == nil || ["kind","businessDate","entries"].contains(where: { prior?[$0] != value[$0] })) { throw AccountLedgerError.invalid("请先撤销关联退款，再更正原消费金额、日期或账户。") }
        if voided, let prior, canDiscardOpening(prior,accounts: accounts,includeVoided: true), unchangedOpening(value,prior) { return }
        if let prior, text(prior,"kind") == "opening", prior != value { throw AccountLedgerError.invalid("期初须通过账户核对调整。") }
        if kind == "opening", let prior, text(prior,"kind") != "opening" { throw AccountLedgerError.invalid("普通流水不能更改为期初。") }
        if kind == "opening" {
            let funding = try entries(value).filter { text($0,"accountId") != book + "_opening" }
            guard funding.count == 1, let a = map[text(funding[0],"accountId")], try openingMatches(a,value) else { throw AccountLedgerError.invalid("期初分录必须与账户确认的唯一日期、金额和来源一致。") }
        }
        for entry in try entries(value) {
            let accountID = text(entry,"accountId")
            guard let account = map[accountID] else { throw AccountLedgerError.invalid("账户不存在、不属于当前账本或已归档。") }
            if account["archived"] == .bool(true) { guard voided, let prior, try basis(prior) == basis(value) else { throw AccountLedgerError.invalid("账户已归档。") } }
            let opened = text(account,"openingDate"); guard opened.isEmpty || date >= opened else { throw AccountLedgerError.invalid("流水早于账户开通日期。") }
            let type = text(account,"accountType"); let positive = try AccountLedgerContract.minor(text(entry,"amountMinor")) > 0
            let valid = entryAllowed(kind: kind,type: type,positive: positive,account: accountID,book: book)
            guard valid else { throw AccountLedgerError.invalid("交易类型与分录方向或账户不匹配。") }
        }
        guard kind == "refund", !voided else { return }
        guard let original = transactions.first(where: { text($0,"id") == text(value,"originalTransactionId") }), text(original,"bookId") == book, text(original,"kind") == "expense", original["voided"] != .bool(true), date >= text(original,"businessDate") else { throw AccountLedgerError.invalid("原消费无效或退款早于原消费。") }
        guard !text(value,"originalRevisionId").isEmpty, try text(value,"originalBasis") == basis(original) else { throw AccountLedgerError.invalid("原消费依据已变化，请重新核对退款。") }
        var refunded = Decimal.zero
        for tx in transactions where text(tx,"kind") == "refund" && text(tx,"originalTransactionId") == text(original,"id") && text(tx,"id") != id && tx["voided"] != .bool(true) { refunded += try positive(tx) }
        guard try refunded + positive(value) <= positive(original) else { throw AccountLedgerError.invalid("退款超过剩余可退金额。") }
        var categories = Set<String>(); for entry in try entries(original) { if try AccountLedgerContract.minor(text(entry,"amountMinor")) > 0 { categories.insert(text(entry,"accountId")) } }
        for entry in try entries(value) { if try AccountLedgerContract.minor(text(entry,"amountMinor")) < 0, !categories.contains(text(entry,"accountId")) { throw AccountLedgerError.invalid("退款分类须关联原消费分类。") } }
    }
}
