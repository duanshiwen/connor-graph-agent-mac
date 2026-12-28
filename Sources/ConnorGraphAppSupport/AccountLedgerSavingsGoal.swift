import Foundation
import CryptoKit
enum AccountLedgerSavingsGoal {
    typealias Record = [String: ConnorJSONValue]
    private static let fields = ["schemaVersion","id","bookId","revisionId","parentRevisionId","kind","goalVersion","creationKey","goalRevisionId","name","currency","accountId","targetMinor","dueDate","status"]
    private static let immutable = ["id","bookId","kind","goalVersion","creationKey","goalRevisionId","accountId","currency"]
    private static func t(_ value: Record,_ key: String) -> String { AccountLedgerContract.text(value,key) }
    private static func require(_ condition: Bool) throws { if !condition { throw AccountLedgerError.invalid("储蓄目标身份、版本或字段无效。") } }
    private static func id(_ value: String) -> Bool { !value.isEmpty && value.utf8.count <= 128 && value.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95 } }
    private static func number(_ value: Record,_ key: String,_ expected: Int) -> Bool { guard case let .number(n)? = value[key] else { return false }; return Int(exactly: n) == expected }
    private static func day(_ value: String) -> Bool {
        let bytes = Array(value.utf8); guard bytes.count == 10, bytes[4] == 45, bytes[7] == 45, bytes.enumerated().allSatisfy({ $0.offset == 4 || $0.offset == 7 || (48...57).contains($0.element) }) else { return false }
        let parts = value.split(separator: "-"); guard let year = Int(parts[0]),let month = Int(parts[1]),let date = Int(parts[2]),(1...9999).contains(year),(1...12).contains(month) else { return false }; let leap = year % 4 == 0 && (year % 100 != 0 || year % 400 == 0); return (1...[31,leap ? 29 : 28,31,30,31,30,31,31,30,31,30,31][month-1]).contains(date)
    }
    static func isGoal(collection: String,value: Record?) -> Bool { guard collection == "finance_plans",let value else { return false }; return t(value,"kind") == "savings_goal" || t(value,"id").hasPrefix("goal_") || value["goalVersion"] != nil }
    static func validate(collection: String,value: Record) throws {
        guard isGoal(collection: collection,value: value) else { return }
        try require(value.allSatisfy { fields.contains($0.key) && $0.value != .null } && fields.filter { $0 != "parentRevisionId" }.allSatisfy { value[$0] != nil } && number(value,"schemaVersion",2) && number(value,"goalVersion",1))
        try require(fields.filter { !["schemaVersion","goalVersion","parentRevisionId"].contains($0) }.allSatisfy { if case .string? = value[$0] { return true }; return false } && ["id","bookId","revisionId","accountId"].allSatisfy { id(t(value,$0)) })
        let creation = t(value,"creationKey"); try require(creation.utf8.count == 64 && creation.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }); try require(t(value,"kind") == "savings_goal" && t(value,"id") == "goal_" + creation.prefix(24) && t(value,"goalRevisionId") == "rev_goal_" + creation.prefix(24))
        if let parent = value["parentRevisionId"] { guard case let .string(p) = parent,id(p),p != t(value,"revisionId") else { throw AccountLedgerError.invalid("目标父版本无效。") } }; try require(t(value,"revisionId") == t(value,"goalRevisionId") ? value["parentRevisionId"] == nil : value["parentRevisionId"] != nil)
        let name = t(value,"name"); let target = try AccountLedgerContract.minor(t(value,"targetMinor")); try require((1...512).contains(name.utf8.count) && name.utf8.contains { $0 != 32 } && !name.utf8.contains { $0 < 32 || $0 == 127 } && ["CNY","USD","HKD","EUR","JPY"].contains(t(value,"currency")) && ["active","paused","ended"].contains(t(value,"status")) && target > 0 && day(t(value,"dueDate")))
    }
    static func build(book: String,account: String,name: String,currency: String,target: String,dueDate: String,request: String) throws -> Record {
        try require(!request.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && request.utf16.count <= 128 && !request.contains("\0")); let creation = SHA256.hash(data: Data(request.utf8)).map { String(format: "%02x",$0) }.joined(); let suffix = String(creation.prefix(24))
        let value: Record = ["schemaVersion": .number(2),"id": .string("goal_" + suffix),"bookId": .string(book),"revisionId": .string("rev_goal_" + suffix),"kind": .string("savings_goal"),"goalVersion": .number(1),"creationKey": .string(creation),"goalRevisionId": .string("rev_goal_" + suffix),"name": .string(name),"currency": .string(currency),"accountId": .string(account),"targetMinor": .string(target),"dueDate": .string(dueDate),"status": .string("active")]; try validate(collection: "finance_plans",value: value); return value
    }
    static func checkWrite(collection: String,value: Record,old: Record?) throws {
        guard isGoal(collection: collection,value: value) || isGoal(collection: collection,value: old) else { return }; try require(isGoal(collection: collection,value: value)); try validate(collection: collection,value: value)
        guard let old else { try require(t(value,"revisionId") == t(value,"goalRevisionId")); return }; try require(isGoal(collection: collection,value: old)); try validate(collection: collection,value: old); try require(immutable.allSatisfy { value[$0] == old[$0] } && t(value,"parentRevisionId") == t(old,"revisionId") && (t(old,"status") != "ended" || t(value,"status") == "ended"))
    }
}
