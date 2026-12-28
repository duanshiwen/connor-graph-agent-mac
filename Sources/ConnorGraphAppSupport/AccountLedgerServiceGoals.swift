import Foundation
import CryptoKit
extension AccountLedgerService {
    private typealias GoalRecord = [String: ConnorJSONValue]
    private func goalText(_ value: GoalRecord?,_ key: String) -> String { AccountLedgerContract.text(value ?? [:],key) }
    private func goalRevision(_ request: String,_ phase: String) throws -> String { guard !request.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,request.utf16.count <= 128,!request.contains("\0") else { throw AccountLedgerError.invalid("请求标识无效。") }; return "rev_goal_" + phase + "_" + SHA256.hash(data: Data(request.utf8)).map { String(format: "%02x",$0) }.joined().prefix(24) }
    private func goalRoot(_ book: String,_ id: String) throws -> GoalRecord { guard let value = try store.get(collection: "finance_plans",id: id),goalText(value,"bookId") == book,AccountLedgerSavingsGoal.isGoal(collection: "finance_plans",value: value) else { throw AccountLedgerError.invalid("找不到当前账本的储蓄目标。") }; try AccountLedgerContract.validate(collection: "finance_plans",value: value); return value }
    private func goalInputs(_ book: String,_ account: String,_ currency: String) throws {
        let b = try scheduleBook(book,write: true); let a = try store.get(collection: "finance_accounts",id: account); let conflicts = try store.conflicts(bookID: book)
        guard goalText(b,"currency") == currency,let a,goalText(a,"bookId") == book,goalText(a,"accountType") == "asset",account != book + "_receivable",a["archived"] != .bool(true),!conflicts.contains(where: { goalText($0,"collection") == "finance_accounts" && goalText($0,"id") == account }) else { throw AccountLedgerError.invalid("请选择当前账本未归档、无争议的资金资产账户与相同币种。") }
    }
    public func savingsGoals(bookID: String,includeEnded: Bool = false,accountID: String = "",offset: Int = 0,limit: Int = 100) throws -> [String: ConnorJSONValue] { try store.inContext { try store.transaction {
        guard (0...100000).contains(offset),(1...200).contains(limit) else { throw AccountLedgerError.invalid("目标分页无效。") }; _ = try scheduleBook(bookID)
        let rows = try store.list(collection: "finance_plans",bookID: bookID).filter { AccountLedgerSavingsGoal.isGoal(collection: "finance_plans",value: $0) && (includeEnded || goalText($0,"status") != "ended") && (accountID.isEmpty || goalText($0,"accountId") == accountID) }.sorted { a,b in let x = goalText(a,"dueDate"),y = goalText(b,"dueDate"); return x == y ? goalText(a,"id") < goalText(b,"id") : x < y }
        return ["state": .string("savings_goals"),"bookId": .string(bookID),"totalCount": .number(Double(rows.count)),"offset": .number(Double(offset)),"limit": .number(Double(limit)),"hasMore": .bool(offset + limit < rows.count),"rows": .array(rows.dropFirst(offset).prefix(limit).map(ConnorJSONValue.object)),"postedTransactionCount": .number(0)]
    } } }
    public func createSavingsGoal(bookID: String,accountID: String,name: String,currency: String,targetMinor: String,dueDate: String,requestID: String) throws -> [String: ConnorJSONValue] {
        let value = try AccountLedgerSavingsGoal.build(book: bookID,account: accountID,name: name,currency: currency,target: targetMinor,dueDate: dueDate,request: requestID)
        return try store.inContext { try store.transaction {
            if let prior = try store.goalReceipt(requestID: requestID) { let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]; let old = try encoder.encode(prior); let expected = try encoder.encode(value); guard old == expected else { throw AccountLedgerError.invalid("同一请求不能改变目标内容。") }; return prior }
            try goalInputs(bookID,accountID,currency); try store.save(collection: "finance_plans",value: value,requestID: requestID); return value
        } }
    }
    public func updateSavingsGoal(bookID: String,id: String,name: String,targetMinor: String,dueDate: String,expectedRevisionID: String,requestID: String) throws -> [String: ConnorJSONValue] {
        let revision = try goalRevision(requestID,"update")
        return try store.inContext { try store.transaction {
            if let prior = try store.goalReceipt(requestID: requestID) { guard goalText(prior,"bookId") == bookID,goalText(prior,"id") == id,goalText(prior,"parentRevisionId") == expectedRevisionID,goalText(prior,"revisionId") == revision,goalText(prior,"name").utf8.elementsEqual(name.utf8),goalText(prior,"targetMinor") == targetMinor,goalText(prior,"dueDate") == dueDate else { throw AccountLedgerError.invalid("同一请求不能改变目标调整内容。") }; return prior }
            var value = try goalRoot(bookID,id); guard goalText(value,"revisionId") == expectedRevisionID,goalText(value,"status") != "ended" else { throw AccountLedgerError.invalid("目标已变化或已结束，请重新查看。") }; try goalInputs(bookID,goalText(value,"accountId"),goalText(value,"currency")); value["parentRevisionId"] = .string(expectedRevisionID); value["revisionId"] = .string(revision); value["name"] = .string(name); value["targetMinor"] = .string(targetMinor); value["dueDate"] = .string(dueDate); try AccountLedgerContract.validate(collection: "finance_plans",value: value); try store.save(collection: "finance_plans",value: value,requestID: requestID); return value
        } }
    }
    public func setSavingsGoalStatus(bookID: String,id: String,status: String,expectedRevisionID: String,requestID: String) throws -> [String: ConnorJSONValue] {
        let revision = try goalRevision(requestID,"status")
        return try store.inContext { try store.transaction {
            if let prior = try store.goalReceipt(requestID: requestID) { guard goalText(prior,"bookId") == bookID,goalText(prior,"id") == id,goalText(prior,"parentRevisionId") == expectedRevisionID,goalText(prior,"revisionId") == revision,goalText(prior,"status") == status else { throw AccountLedgerError.invalid("同一请求不能改变目标状态操作。") }; return prior }
            _ = try scheduleBook(bookID,write: true); var value = try goalRoot(bookID,id); guard goalText(value,"revisionId") == expectedRevisionID else { throw AccountLedgerError.invalid("目标已变化，请重新查看。") }; if status == "active" { try goalInputs(bookID,goalText(value,"accountId"),goalText(value,"currency")) }; value["parentRevisionId"] = .string(expectedRevisionID); value["revisionId"] = .string(revision); value["status"] = .string(status); try AccountLedgerContract.validate(collection: "finance_plans",value: value); try store.save(collection: "finance_plans",value: value,requestID: requestID); return value
        } }
    }
}
