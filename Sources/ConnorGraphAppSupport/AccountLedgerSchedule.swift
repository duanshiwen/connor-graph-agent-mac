import Foundation
import CryptoKit

/// Expected schedule metadata. Never generates financial entries.
enum AccountLedgerSchedule {
    typealias Record = [String: ConnorJSONValue]
    private static let fields = ["schemaVersion","id","bookId","revisionId","parentRevisionId","kind","scheduleVersion","creationKey","scheduleRevisionId","name","currency","scheduleType","fromAccountId","toAccountId","startDate","untilExclusive","anchorDay","intervalMonths","leadDays","expectedMinor","status"]
    private static let numeric = ["schemaVersion","scheduleVersion","anchorDay","intervalMonths","leadDays"]
    private static func t(_ v: Record?,_ k: String) -> String { AccountLedgerContract.text(v ?? [:],k) }
    private static func require(_ condition: Bool) throws { guard condition else { throw AccountLedgerError.invalid("周期计划的字段、状态或日期无效。") } }
    private static func id(_ s: String) -> Bool { !s.isEmpty && s.utf8.count <= 128 && s.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 95 || $0 == 45 } }
    static func isSchedule(collection: String,value: Record?) -> Bool { guard collection == "finance_plans", let value else { return false }; return t(value,"kind") == "schedule" || t(value,"id").hasPrefix("schedule_") || value["scheduleVersion"] != nil }
    static func validate(collection: String,value v: Record) throws {
        guard isSchedule(collection: collection,value: v) else { return }
        try require(v.allSatisfy { fields.contains($0.key) && $0.value != .null } && fields.filter { $0 != "parentRevisionId" }.allSatisfy { v[$0] != nil })
        try require(fields.filter { !numeric.contains($0) && $0 != "parentRevisionId" }.allSatisfy { if case .string? = v[$0] { return true }; return false })
        for k in numeric { guard case let .number(n)? = v[k], Int(exactly: n) != nil else { throw AccountLedgerError.invalid("周期字段须为整数。") } }
        try require(v["schemaVersion"] == .number(2) && v["scheduleVersion"] == .number(1)); let creation = t(v,"creationKey"); try require(creation.utf8.count == 64 && creation.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }); let h = String(creation.prefix(24))
        try require(t(v,"kind") == "schedule" && t(v,"id") == "schedule_" + h && t(v,"scheduleRevisionId") == "rev_schedule_" + h && ["id","bookId","revisionId","fromAccountId","toAccountId"].allSatisfy { id(t(v,$0)) } && t(v,"fromAccountId") != t(v,"toAccountId"))
        if let parent = v["parentRevisionId"] { guard case let .string(p) = parent, id(p), p != t(v,"revisionId") else { throw AccountLedgerError.invalid("周期父版本无效。") } }; try require(t(v,"revisionId") == t(v,"scheduleRevisionId") ? v["parentRevisionId"] == nil : v["parentRevisionId"] != nil)
        let name = t(v,"name"); let expected = try AccountLedgerContract.minor(t(v,"expectedMinor")); try require((1...512).contains(name.utf8.count) && name.utf8.contains { $0 != 32 } && !name.utf8.contains { $0 < 32 || $0 == 127 } && ["CNY","USD","HKD","EUR","JPY"].contains(t(v,"currency")) && ["subscription","repayment"].contains(t(v,"scheduleType")) && ["active","paused","ended"].contains(t(v,"status")) && (0...365).contains(integer(v,"leadDays")) && expected >= 0)
        _ = try AccountLedgerRecurrence.preview(startDate: t(v,"startDate"),anchorDay: integer(v,"anchorDay"),intervalMonths: integer(v,"intervalMonths"),from: t(v,"startDate"),toExclusive: t(v,"untilExclusive"),offset: 0,limit: 1)
    }
    private static func integer(_ v: Record,_ k: String) -> Int { AccountLedgerImportDraft.integer(v,k) ?? -1 }
    static func build(book: String,name: String,currency: String,type: String,fromAccount: String,toAccount: String,start: String,until: String,anchor: Int,months: Int,lead: Int,expected: String,request: String) throws -> Record {
        try require(!request.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && request.utf16.count <= 128 && !request.contains("\0")); let creation = SHA256.hash(data: Data(request.utf8)).map { String(format: "%02x",$0) }.joined(); let h = String(creation.prefix(24))
        let v: Record = ["schemaVersion": .number(2),"id": .string("schedule_" + h),"bookId": .string(book),"revisionId": .string("rev_schedule_" + h),"kind": .string("schedule"),"scheduleVersion": .number(1),"creationKey": .string(creation),"scheduleRevisionId": .string("rev_schedule_" + h),"name": .string(name),"currency": .string(currency),"scheduleType": .string(type),"fromAccountId": .string(fromAccount),"toAccountId": .string(toAccount),"startDate": .string(start),"untilExclusive": .string(until),"anchorDay": .number(Double(anchor)),"intervalMonths": .number(Double(months)),"leadDays": .number(Double(lead)),"expectedMinor": .string(expected),"status": .string("active")]; try validate(collection: "finance_plans",value: v); return v
    }
    static func checkWrite(collection: String,value v: Record,old: Record?) throws { guard isSchedule(collection: collection,value: v) || isSchedule(collection: collection,value: old) else { return }; try require(isSchedule(collection: collection,value: v)); try validate(collection: collection,value: v); if let old { try require(isSchedule(collection: collection,value: old) && ["id","bookId","kind","scheduleVersion","creationKey","scheduleRevisionId"].allSatisfy { v[$0] == old[$0] }) } else { try require(t(v,"revisionId") == t(v,"scheduleRevisionId") && v["parentRevisionId"] == nil) } }
    static func preview(_ plan: Record,from: String,to: String,offset: Int = 0,limit: Int = 100) throws -> Record {
        try require(isSchedule(collection: "finance_plans",value: plan)); try validate(collection: "finance_plans",value: plan); var result = try AccountLedgerRecurrence.preview(startDate: t(plan,"startDate"),anchorDay: integer(plan,"anchorDay"),intervalMonths: integer(plan,"intervalMonths"),from: from,toExclusive: to,offset: offset,limit: limit)
        let until = t(plan,"untilExclusive"); let clipped = until == "10000-01-01" ? to : to == "10000-01-01" ? until : min(to,until)
        if clipped != "10000-01-01" && from >= clipped { result["rows"] = .array([]); result["totalCount"] = .number(0); result["hasMore"] = .bool(false) } else { result = try AccountLedgerRecurrence.preview(startDate: t(plan,"startDate"),anchorDay: integer(plan,"anchorDay"),intervalMonths: integer(plan,"intervalMonths"),from: from,toExclusive: clipped,offset: offset,limit: limit) }; result["state"] = .string("schedule_preview"); result["plan"] = .object(plan); result["trackingActive"] = .bool(t(plan,"status") == "active"); return result
    }
}
