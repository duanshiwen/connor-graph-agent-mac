import Foundation

/// Balance adjustments are immutable nodes adopted through the selected account head.
enum AccountLedgerAdjustment {
    typealias Record = [String: ConnorJSONValue]
    private static func text(_ value: Record, _ key: String) -> String { AccountLedgerContract.text(value,key) }
    private static func absent(_ value: Record, _ key: String) -> Bool { value[key] == nil || value[key] == .null }
    private static func validID(_ value: String) -> Bool { value.range(of: #"^[a-zA-Z0-9_-]{1,128}$"#,options: .regularExpression) != nil }
    static func validatePair(_ value: Record, id: String, revision: String) throws {
        if absent(value,id), absent(value,revision) { return }
        guard validID(text(value,id)), validID(text(value,revision)) else { throw AccountLedgerError.invalid("调整链来源和修订必须成对提供。") }
    }
    static func validateShape(_ value: Record) throws {
        try validatePair(value,id: "previousAdjustmentId",revision: "previousAdjustmentRevisionId")
        let book = text(value,"bookId"); let account = text(value,"accountId"); let entries = try AccountLedgerBusinessRules.entries(value)
        guard validID(account), account != book + "_adjustment", text(value,"basis").range(of: #"^[0-9a-f]{64}$"#,options: .regularExpression) != nil, entries.count == 2 else { throw AccountLedgerError.invalid("余额调整依据无效。") }
        let target = entries.filter { text($0,"accountId") == account }
        guard target.count == 1, entries.contains(where: { text($0,"accountId") == book + "_adjustment" }) else { throw AccountLedgerError.invalid("余额调整必须使用目标资金账户和本账本调整权益。") }
        let observed = try AccountLedgerContract.minor(text(value,"observedMinor")); let delta = try AccountLedgerContract.minor(text(target[0],"amountMinor"))
        guard text(value,"ledgerMinor") == NSDecimalNumber(decimal: observed - delta).stringValue else { throw AccountLedgerError.invalid("调整差额与观察余额、原账面余额不一致。") }
    }
    struct Chain { let ready: Bool; let adopted: Set<String> }
    static func selected(_ account: Record, accounts: [Record], transactions: [Record], conflicts: [Record]) -> Chain {
        var adopted = Set<String>(); let book = text(account,"bookId"); let accountID = text(account,"id")
        var id = text(account,"adjustmentHeadId"); var revision = text(account,"adjustmentHeadRevisionId")
        let keys = Set(conflicts.map { text($0,"collection") + "|" + text($0,"id") })
        if keys.contains("finance_books|" + book) || keys.contains("finance_accounts|" + accountID) { return Chain(ready: false,adopted: adopted) }
        if id.isEmpty { return Chain(ready: revision.isEmpty,adopted: adopted) }
        guard account["openingKnown"] == .bool(true), !keys.contains("finance_accounts|" + book + "_adjustment"), accounts.contains(where: { text($0,"id") == book + "_adjustment" && text($0,"bookId") == book && text($0,"accountType") == "equity" }) else { return Chain(ready: false,adopted: adopted) }
        let map = Dictionary(uniqueKeysWithValues: transactions.map { (text($0,"id"),$0) })
        while !id.isEmpty {
            guard adopted.insert(id).inserted, !keys.contains("finance_transactions|" + id), let node = map[id], text(node,"revisionId") == revision, text(node,"kind") == "adjustment", text(node,"bookId") == book, text(node,"accountId") == accountID, node["voided"] != .bool(true) else { return Chain(ready: false,adopted: adopted) }
            do { try validateShape(node) } catch { return Chain(ready: false,adopted: adopted) }
            let date = text(account,"openingDate"); if !date.isEmpty && text(node,"businessDate") < date { return Chain(ready: false,adopted: adopted) }
            id = text(node,"previousAdjustmentId"); revision = text(node,"previousAdjustmentRevisionId")
        }
        return Chain(ready: revision.isEmpty,adopted: adopted)
    }
    static func canDiscard(_ node: Record, accounts: [Record], transactions: [Record], conflicts: [Record], includeVoided: Bool = false) throws -> Bool {
        guard text(node,"kind") == "adjustment", includeVoided || node["voided"] != .bool(true) else { return false }
        let book = text(node,"bookId"); let id = text(node,"id")
        guard let account = accounts.first(where: { text($0,"id") == text(node,"accountId") && text($0,"bookId") == book && ["asset","liability"].contains(text($0,"accountType")) }), account["openingKnown"] == .bool(true), !absent(account,"openingMinor"), text(account,"id") != book + "_receivable" else { return false }
        if try AccountLedgerProjection.pendingAccounts(book: book,accounts: accounts,transactions: transactions,conflicts: conflicts).contains(text(account,"id")) { return false }
        let chain = selected(account,accounts: accounts,transactions: transactions,conflicts: conflicts)
        return chain.ready && !chain.adopted.contains(id) && !transactions.contains(where: { $0["voided"] != .bool(true) && text($0,"previousAdjustmentId") == id }) && !conflicts.contains(where: { ["finance_books","finance_accounts"].contains(text($0,"collection")) || text($0,"id") == id })
    }
    static func samePayload(_ a: Record, _ b: Record, ignoring: [String] = []) -> Bool {
        let ignored = Set(["revisionId","parentRevisionId","voided"] + ignoring)
        return a.filter { !ignored.contains($0.key) } == b.filter { !ignored.contains($0.key) }
    }
    static func validateHead(_ value: Record, old: Record?, accounts: [Record], transactions: [Record], conflicts: [Record]) throws {
        guard let old else { if !absent(value,"adjustmentHeadId") { throw AccountLedgerError.invalid("新账户不能直接采用调整链。") }; return }
        if value["adjustmentHeadId"] == old["adjustmentHeadId"], value["adjustmentHeadRevisionId"] == old["adjustmentHeadRevisionId"] { return }
        let book = text(value,"bookId"); let id = text(value,"id")
        guard ["asset","liability"].contains(text(old,"accountType")), id != book + "_receivable", old["archived"] != .bool(true), old["openingKnown"] == .bool(true), value["voided"] == old["voided"], samePayload(value,old,ignoring: ["adjustmentHeadId","adjustmentHeadRevisionId"]), let node = transactions.first(where: { text($0,"id") == text(value,"adjustmentHeadId") }), text(node,"previousAdjustmentId") == text(old,"adjustmentHeadId"), text(node,"previousAdjustmentRevisionId") == text(old,"adjustmentHeadRevisionId"), selected(old,accounts: accounts,transactions: transactions,conflicts: conflicts).ready, selected(value,accounts: accounts,transactions: transactions,conflicts: conflicts).ready else { throw AccountLedgerError.invalid("账户只能原子追加经过核对的余额调整，不能回退或改写调整链。") }
        if try AccountLedgerProjection.pendingAccounts(book: book,accounts: accounts,transactions: transactions,conflicts: conflicts).contains(id) { throw AccountLedgerError.invalid("调整账户依赖尚未齐备。") }
    }
    static func checkNew(_ node: Record, book: Record, accounts: [Record], transactions: [Record], conflicts: [Record]) throws {
        guard node["voided"] != .bool(true), let account = accounts.first(where: { text($0,"id") == text(node,"accountId") }) else { throw AccountLedgerError.invalid("找不到有效调整账户。") }
        guard text(node,"previousAdjustmentId") == text(account,"adjustmentHeadId"), text(node,"previousAdjustmentRevisionId") == text(account,"adjustmentHeadRevisionId") else { throw AccountLedgerError.invalid("调整链已变化，请重新预览。") }
        let preview = try AccountLedgerReconciliation.preview(book: book,accounts: accounts,transactions: transactions,conflicts: conflicts,accountID: text(node,"accountId"),date: text(node,"businessDate"),observed: text(node,"observedMinor"))
        guard text(preview,"status") == "difference", ["basis","ledgerMinor"].allSatisfy({ preview[$0] == node[$0] }) else { throw AccountLedgerError.invalid("余额或核对依据已变化，请重新预览；未知期初和待核对状态不能直接调整。") }
    }
    static func validateWrite(collection: String, value: Record, old: Record?, deleted: Bool, book: Record, accounts: [Record], transactions: [Record], conflicts: [Record]) throws {
        if collection == "finance_transactions", text(value,"kind") == "adjustment" || old.map({ text($0,"kind") == "adjustment" }) == true {
            guard !deleted else { throw AccountLedgerError.invalid("调整依据不能直接删除。") }
            if let old { guard try canDiscard(old,accounts: accounts,transactions: transactions,conflicts: conflicts,includeVoided: true) else { throw AccountLedgerError.invalid("只能处置当前完整采用链之外、没有有效后继的调整候选，请先核对版本。") } }
            else { try checkNew(value,book: book,accounts: accounts,transactions: transactions,conflicts: conflicts) }
        }
        if collection == "finance_accounts" {
            guard !deleted || absent(value,"adjustmentHeadId") else { throw AccountLedgerError.invalid("采用调整依据的账户不能直接删除。") }
            try validateHead(value,old: old,accounts: accounts,transactions: transactions,conflicts: conflicts)
            if let old, text(old,"adjustmentHeadId") != text(value,"adjustmentHeadId"), let node = transactions.first(where: { text($0,"id") == text(value,"adjustmentHeadId") }) {
                try checkNew(node,book: book,accounts: accounts,transactions: transactions.filter { text($0,"id") != text(node,"id") },conflicts: conflicts)
            }
        }
    }
    static func validateResolution(_ value: Record, old: Record?, deleted: Bool, accounts: [Record], transactions: [Record], conflicts: [Record]) throws {
        if text(value,"kind") != "adjustment", old.map({ text($0,"kind") != "adjustment" }) != false { return }
        guard !deleted, let old, text(value,"kind") == "adjustment", value["voided"] == .bool(true), samePayload(value,old), try canDiscard(old,accounts: accounts,transactions: transactions,conflicts: conflicts.filter { text($0,"collection") != "finance_transactions" || text($0,"id") != text(value,"id") },includeVoided: true) else { throw AccountLedgerError.invalid("调整依据不可改写；请先核对账户采用链，只能选择保留载荷的候选撤销版本。") }
    }
}
