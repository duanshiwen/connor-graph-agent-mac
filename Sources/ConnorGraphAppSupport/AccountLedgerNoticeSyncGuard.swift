import Foundation

// Routing-only state; account sync content and local storage keep their existing formats.
enum AccountLedgerNoticeSyncGuard {
    static func isRecord(collection: String,id: String) -> Bool { collection == "finance_plans" && (id.hasPrefix("notice_") || id.hasPrefix("alertnotice_")) }
    static func build(collection: String,id: String,clear: ConnorJSONValue) throws -> [String: ConnorJSONValue]? {
        if !isRecord(collection: collection,id: id) {
            if case let .object(value) = clear, (AccountLedgerScheduleNotice.isNotice(collection: collection,value: value) || AccountLedgerBudgetAlertNotice.isNotice(collection: collection,value: value)) { throw AccountLedgerError.invalid("提醒投递标识不一致。") }
            return nil
        }
        guard case let .object(value) = clear, AccountLedgerContract.text(value,"id") == id, (AccountLedgerScheduleNotice.isNotice(collection: collection,value: value) || AccountLedgerBudgetAlertNotice.isNotice(collection: collection,value: value)) else { throw AccountLedgerError.invalid("提醒投递内容无效。") }
        try AccountLedgerContract.validate(collection: collection,value: value)
        var header: [String: ConnorJSONValue] = ["v": .number(1)]
        for key in ["noticeKey","creationKey","revisionId","parentRevisionId","deviceId","attemptNo","state"] { if let field = value[key] { header[key] = field } }
        if AccountLedgerBudgetAlertNotice.isNotice(collection: collection,value: value) { header["noticeKey"] = value["alertNoticeKey"] }
        return header
    }
    static func validateReceived(collection: String,id: String,clear: ConnorJSONValue,header: [String: ConnorJSONValue]?) throws {
        guard try build(collection: collection,id: id,clear: clear) == header else { throw AccountLedgerError.invalid("提醒投递状态头缺失或与内容不一致，请同步更新客户端。") }
    }
}
