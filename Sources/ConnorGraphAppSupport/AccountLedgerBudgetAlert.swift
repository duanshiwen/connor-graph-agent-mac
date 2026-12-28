import Foundation
import CryptoKit

/// Ordinary threshold settings only. No notification is sent by these factories.
enum AccountLedgerBudgetAlert {
    typealias Record = [String: ConnorJSONValue]
    private static let fields = ["schemaVersion","id","bookId","revisionId","parentRevisionId","kind","alertVersion","alertKey","creationKey","alertRevisionId","budgetId","deviceId","enabled","thresholdBasisPoints"]
    private static let immutable = ["id","bookId","kind","alertVersion","alertKey","creationKey","alertRevisionId","budgetId"]
    private static func t(_ v: Record?,_ key: String) -> String { AccountLedgerContract.text(v ?? [:],key) }
    private static func require(_ value: Bool) throws { guard value else { throw AccountLedgerError.invalid("预算阈值设置的字段、身份或版本无效。") } }
    private static func id(_ value: String) -> Bool { (1...128).contains(value.utf8.count) && value.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 95 || $0 == 45 } }
    private static func hex(_ value: String) -> Bool { value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) } }
    private static func sha(_ value: String) -> String { SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x",$0) }.joined() }
    static func isAlert(collection: String,value: Record?) -> Bool { guard collection == "finance_plans", let value else { return false }; return t(value,"kind") == "budget_alert_config" || t(value,"id").hasPrefix("alertcfg_") || value["alertVersion"] != nil }
    static func key(book: String,budget: String) throws -> String { try require(id(book) && id(budget)); return sha(["budget-alert-config-v1",book,budget].map { String($0.utf8.count) + ":" + $0 }.joined()) }
    static func validate(collection: String,value: Record) throws {
        guard isAlert(collection: collection,value: value) else { return }
        try require(value.allSatisfy { fields.contains($0.key) && $0.value != .null } && fields.filter { $0 != "parentRevisionId" }.allSatisfy { value[$0] != nil } && value["schemaVersion"] == .number(2) && value["alertVersion"] == .number(1))
        for key in fields where !["schemaVersion","alertVersion","enabled","thresholdBasisPoints","parentRevisionId"].contains(key) { guard case .string? = value[key] else { throw AccountLedgerError.invalid("阈值字段须为明确文本。") } }
        guard case .bool? = value["enabled"] else { throw AccountLedgerError.invalid("阈值开关须为布尔值。") }
        try require(["id","bookId","revisionId","budgetId","deviceId"].allSatisfy { id(t(value,$0)) })
        let k = t(value,"alertKey"), creation = t(value,"creationKey"), origin = t(value,"alertRevisionId")
        try require(t(value,"kind") == "budget_alert_config" && hex(k) && hex(creation) && k == key(book: t(value,"bookId"),budget: t(value,"budgetId")) && t(value,"id") == "alertcfg_" + k.prefix(24) && origin == "rev_alertcfg_" + creation.prefix(24))
        if t(value,"revisionId") == origin { try require(value["parentRevisionId"] == nil) } else { guard case let .string(parent)? = value["parentRevisionId"] else { throw AccountLedgerError.invalid("阈值父版本须为文本。") }; try require(id(parent) && parent != t(value,"revisionId")) }
        guard case let .array(points)? = value["thresholdBasisPoints"], (1...12).contains(points.count) else { throw AccountLedgerError.invalid("阈值须为1至12项数组。") }; var previous = 0
        for point in points { guard case let .number(raw) = point,let number = Int(exactly: raw), number > previous,number <= 100000 else { throw AccountLedgerError.invalid("阈值须递增且在1至100000范围。") }; previous = number }
    }
    static func build(book: String,budget: String,device: String,enabled: Bool,thresholds: [Int],request: String,old: Record? = nil) throws -> Record {
        try require((1...128).contains(request.utf16.count) && !request.contains("\0") && request.contains { !" \t\r\n".contains($0) }); let creation = sha(request), k = try key(book: book,budget: budget); let origin = "rev_alertcfg_" + creation.prefix(24)
        var value: Record = ["schemaVersion": .number(2),"id": .string("alertcfg_" + k.prefix(24)),"bookId": .string(book),"revisionId": .string(origin),"kind": .string("budget_alert_config"),"alertVersion": .number(1),"alertKey": .string(k),"creationKey": .string(creation),"alertRevisionId": .string(origin),"budgetId": .string(budget),"deviceId": .string(device),"enabled": .bool(enabled),"thresholdBasisPoints": .array(thresholds.map { .number(Double($0)) })]
        if let old { try validate(collection: "finance_plans",value: old); try require(isAlert(collection: "finance_plans",value: old)); value["creationKey"] = old["creationKey"]; value["alertRevisionId"] = old["alertRevisionId"]; value["parentRevisionId"] = old["revisionId"]; value["revisionId"] = .string("rev_alertcfg_set_" + creation.prefix(24)) }
        try validate(collection: "finance_plans",value: value); try checkWrite(collection: "finance_plans",value: value,old: old); return value
    }
    static func checkWrite(collection: String,value: Record,old: Record?) throws {
        guard isAlert(collection: collection,value: value) || isAlert(collection: collection,value: old) else { return }; try require(isAlert(collection: collection,value: value)); try validate(collection: collection,value: value)
        if let old { try require(isAlert(collection: collection,value: old)); try validate(collection: collection,value: old); try require(immutable.allSatisfy { value[$0] == old[$0] } && t(value,"parentRevisionId") == t(old,"revisionId")) } else { try require(t(value,"revisionId") == t(value,"alertRevisionId")) }
    }
}
