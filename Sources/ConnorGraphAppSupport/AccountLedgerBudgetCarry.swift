import Foundation
import CryptoKit

/// Ordinary relationship shape only. A factory does not verify available carry or authorize a write.
enum AccountLedgerBudgetCarry {
    typealias Record = [String: ConnorJSONValue]
    private static let fields = ["schemaVersion","id","bookId","revisionId","parentRevisionId","kind","carryVersion","carryKey","creationKey","carryRevisionId","sourceBudgetId","sourceBudgetRevisionId","targetBudgetId","targetBudgetRevisionId","currency","enabled","reason","recordedAt","basis"]
    private static let immutable = ["id","bookId","kind","carryVersion","carryKey","creationKey","carryRevisionId","targetBudgetId","currency"]
    private static let references = ["sourceBudgetId","sourceBudgetRevisionId","targetBudgetId","targetBudgetRevisionId"]
    private static func text(_ v: Record?,_ k: String) -> String { AccountLedgerContract.text(v ?? [:],k) }
    private static func require(_ v: Bool) throws { guard v else { throw AccountLedgerError.invalid("预算结转关系的身份、字段或版本无效。") } }
    private static func id(_ s: String) -> Bool { (1...128).contains(s.utf8.count) && s.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 95 || $0 == 45 } }
    private static func hex(_ s: String,_ length: Int = 64) -> Bool { s.utf8.count == length && s.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) } }
    private static func sha(_ s: String) -> String { SHA256.hash(data: Data(s.utf8)).map { String(format: "%02x",$0) }.joined() }
    private static func request(_ s: String) throws -> String { try require(!s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && s.utf16.count <= 128 && !s.contains("\0")); return sha(s) }
    private static func time(_ s: String) -> Bool {
        let b = Array(s.utf8); guard b.count == 24, b[4] == 45, b[7] == 45, b[10] == 84, b[13] == 58, b[16] == 58, b[19] == 46, b[23] == 90, b.enumerated().allSatisfy({ [4,7,10,13,16,19,23].contains($0.offset) || (48...57).contains($0.element) }), AccountLedgerCSVMapping.validDate(String(decoding: b[0..<10],as: UTF8.self)), let hour = Int(String(decoding: b[11..<13],as: UTF8.self)), let minute = Int(String(decoding: b[14..<16],as: UTF8.self)), let second = Int(String(decoding: b[17..<19],as: UTF8.self)) else { return false }; return hour < 24 && minute < 60 && second < 60
    }
    static func isCarry(collection c: String,value v: Record?) -> Bool { guard c == "finance_plans", let v else { return false }; return text(v,"kind") == "budget_carry" || text(v,"id").hasPrefix("carry_") || v["carryVersion"] != nil }
    static func key(book: String,target: String) throws -> String { try require(id(book) && id(target)); return sha(["budget-carry-v1",book,target].map { String($0.utf8.count) + ":" + $0 }.joined()) }
    static func validate(collection c: String,value v: Record) throws {
        guard isCarry(collection: c,value: v) else { return }; try require(v.allSatisfy { fields.contains($0.key) && $0.value != .null } && fields.filter { $0 != "parentRevisionId" }.allSatisfy { v[$0] != nil } && v["schemaVersion"] == .number(2) && v["carryVersion"] == .number(1))
        try require(fields.filter { !["schemaVersion","carryVersion","enabled","parentRevisionId"].contains($0) }.allSatisfy { if case .string? = v[$0] { return true }; return false }); guard case let .bool(enabled)? = v["enabled"] else { throw AccountLedgerError.invalid("结转状态须为明确布尔值。") }; try require((["id","bookId","revisionId"] + references).allSatisfy { id(text(v,$0)) })
        let k = text(v,"carryKey"); let creation = text(v,"creationKey"); try require(hex(k) && hex(creation) && k == key(book: text(v,"bookId"),target: text(v,"targetBudgetId")) && text(v,"id") == "carry_" + String(k.prefix(24)) && text(v,"carryRevisionId") == "rev_carry_" + String(creation.prefix(24)) && text(v,"kind") == "budget_carry" && text(v,"sourceBudgetId") != text(v,"targetBudgetId"))
        if let parent = v["parentRevisionId"] { guard case let .string(p) = parent, id(p), p != text(v,"revisionId") else { throw AccountLedgerError.invalid("结转父版本无效。") } }; let initial = text(v,"revisionId") == text(v,"carryRevisionId"); let prefix = enabled ? "rev_carry_set_" : "rev_carry_disable_"; let revision = text(v,"revisionId"); try require(initial ? v["parentRevisionId"] == nil && enabled : v["parentRevisionId"] != nil && revision.hasPrefix(prefix) && hex(String(revision.dropFirst(prefix.count)),24))
        let reason = text(v,"reason"); try require(hex(text(v,"basis")) && ["CNY","USD","HKD","EUR","JPY"].contains(text(v,"currency")) && reason.utf8.count <= 4096 && !reason.contains("\0") && (enabled || reason.utf8.contains { ![32,9,13,10].contains($0) }) && time(text(v,"recordedAt"))); try require(JSONEncoder().encode(v).count <= 512 * 1024)
    }
    static func buildSet(book: String,source: String,sourceRevision: String,target: String,targetRevision: String,currency: String,basis: String,reason: String,request requestID: String,recordedAt: String,old: Record? = nil) throws -> Record {
        let h = try request(requestID); let k = try key(book: book,target: target); var v: Record = ["schemaVersion": .number(2),"id": .string("carry_" + String(k.prefix(24))),"bookId": .string(book),"revisionId": .string("rev_carry_" + String(h.prefix(24))),"kind": .string("budget_carry"),"carryVersion": .number(1),"carryKey": .string(k),"creationKey": .string(h),"carryRevisionId": .string("rev_carry_" + String(h.prefix(24))),"sourceBudgetId": .string(source),"sourceBudgetRevisionId": .string(sourceRevision),"targetBudgetId": .string(target),"targetBudgetRevisionId": .string(targetRevision),"currency": .string(currency),"enabled": .bool(true),"reason": .string(reason),"recordedAt": .string(recordedAt),"basis": .string(basis)]
        if let old { try validate(collection: "finance_plans",value: old); try require(isCarry(collection: "finance_plans",value: old)); v["creationKey"] = old["creationKey"]; v["carryRevisionId"] = old["carryRevisionId"]; v["parentRevisionId"] = old["revisionId"]; v["revisionId"] = .string("rev_carry_set_" + String(h.prefix(24))) }; try checkTransition(value: v,old: old); return v
    }
    static func buildDisable(old: Record,basis: String,reason: String,request requestID: String,recordedAt: String) throws -> Record {
        try validate(collection: "finance_plans",value: old); try require(isCarry(collection: "finance_plans",value: old)); let h = try request(requestID); var v = old; v["parentRevisionId"] = old["revisionId"]; v["revisionId"] = .string("rev_carry_disable_" + String(h.prefix(24))); v["enabled"] = .bool(false); v["basis"] = .string(basis); v["reason"] = .string(reason); v["recordedAt"] = .string(recordedAt); try checkTransition(value: v,old: old); return v
    }
    static func checkTransition(value v: Record,old: Record?) throws {
        try require(isCarry(collection: "finance_plans",value: v)); try validate(collection: "finance_plans",value: v); guard let old else { try require(text(v,"revisionId") == text(v,"carryRevisionId") && v["enabled"] == .bool(true)); return }; try require(isCarry(collection: "finance_plans",value: old)); try validate(collection: "finance_plans",value: old); try require(immutable.allSatisfy { v[$0] == old[$0] } && v["parentRevisionId"] == old["revisionId"]); if v["enabled"] == .bool(false) { try require(references.allSatisfy { v[$0] == old[$0] }) }
    }
    static func checkGenericWrite(collection c: String,value v: Record,old: Record?) throws { guard !isCarry(collection: c,value: v), !isCarry(collection: c,value: old) else { throw AccountLedgerError.invalid("请通过完整结转预览启用或停用关系，不能直接改写或删除。") } }
}
