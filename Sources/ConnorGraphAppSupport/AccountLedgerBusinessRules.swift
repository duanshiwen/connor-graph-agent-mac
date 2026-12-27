import Foundation

enum AccountLedgerBusinessRules {
    private static func text(_ value: [String: ConnorJSONValue], _ key: String) -> String { AccountLedgerContract.text(value,key) }
    private static func entries(_ value: [String: ConnorJSONValue]) throws -> [[String: ConnorJSONValue]] {
        guard case .array(let values)? = value["entries"] else { throw AccountLedgerError.invalid("缺少分录。") }
        return try values.map { guard case .object(let entry) = $0 else { throw AccountLedgerError.invalid("分录无效。") }; return entry }
    }
    private static func positive(_ value: [String: ConnorJSONValue]) throws -> Decimal {
        var total = Decimal.zero; for entry in try entries(value) { total += max(0,try AccountLedgerContract.minor(text(entry,"amountMinor"))) }; return total
    }
    static func validate(_ value: [String: ConnorJSONValue], accounts: [[String: ConnorJSONValue]], transactions: [[String: ConnorJSONValue]]) throws {
        let book = text(value,"bookId"); let id = text(value,"id"); let kind = text(value,"kind"); let date = text(value,"businessDate")
        let map = Dictionary(uniqueKeysWithValues: accounts.filter { text($0,"bookId") == book }.map { (text($0,"id"),$0) })
        let prior = transactions.first { text($0,"id") == id }
        let linked = transactions.contains { text($0,"originalTransactionId") == id && $0["voided"] != .bool(true) }
        let voided = value["voided"] == .bool(true)
        if linked && (voided || prior == nil || ["kind","businessDate","entries"].contains(where: { prior?[$0] != value[$0] })) { throw AccountLedgerError.invalid("请先撤销关联退款，再更正原消费金额、日期或账户。") }
        if let prior, text(prior,"kind") == "opening", prior != value { throw AccountLedgerError.invalid("期初须通过账户核对调整。") }
        if kind == "opening", let prior, text(prior,"kind") != "opening" { throw AccountLedgerError.invalid("普通流水不能更改为期初。") }
        let funds = ["asset","liability"]
        for entry in try entries(value) {
            let accountID = text(entry,"accountId")
            guard let account = map[accountID], account["archived"] != .bool(true) else { throw AccountLedgerError.invalid("账户不存在、不属于当前账本或已归档。") }
            let opened = text(account,"openingDate"); guard opened.isEmpty || date >= opened else { throw AccountLedgerError.invalid("流水早于账户开通日期。") }
            let type = text(account,"accountType"); let positive = try AccountLedgerContract.minor(text(entry,"amountMinor")) > 0
            let valid: Bool
            switch kind {
            case "expense": valid = positive ? type == "expense" : funds.contains(type)
            case "income": valid = positive ? funds.contains(type) : type == "income"
            case "refund": valid = positive ? funds.contains(type) : type == "expense"
            case "transfer": valid = funds.contains(type)
            case "repayment": valid = positive ? type == "liability" : type == "asset"
            case "claim": valid = positive ? accountID == book + "_receivable" : funds.contains(type)
            case "opening": valid = funds.contains(type) || accountID == book + "_opening"
            default: valid = false
            }
            guard valid else { throw AccountLedgerError.invalid("交易类型与分录方向或账户不匹配。") }
        }
        guard kind == "refund", !voided else { return }
        guard let original = transactions.first(where: { text($0,"id") == text(value,"originalTransactionId") }), text(original,"bookId") == book, text(original,"kind") == "expense", original["voided"] != .bool(true), date >= text(original,"businessDate") else { throw AccountLedgerError.invalid("原消费无效或退款早于原消费。") }
        var refunded = Decimal.zero
        for tx in transactions where text(tx,"kind") == "refund" && text(tx,"originalTransactionId") == text(original,"id") && text(tx,"id") != id && tx["voided"] != .bool(true) { refunded += try positive(tx) }
        guard try refunded + positive(value) <= positive(original) else { throw AccountLedgerError.invalid("退款超过剩余可退金额。") }
        var categories = Set<String>(); for entry in try entries(original) { if try AccountLedgerContract.minor(text(entry,"amountMinor")) > 0 { categories.insert(text(entry,"accountId")) } }
        for entry in try entries(value) { if try AccountLedgerContract.minor(text(entry,"amountMinor")) < 0, !categories.contains(text(entry,"accountId")) { throw AccountLedgerError.invalid("退款分类须关联原消费分类。") } }
    }
}
