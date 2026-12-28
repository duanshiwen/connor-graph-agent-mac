import Foundation
import CryptoKit

extension AccountLedgerService {
    private typealias NoticeRecord = [String: ConnorJSONValue]
    private func noticeText(_ value: NoticeRecord?,_ key: String) -> String { AccountLedgerContract.text(value ?? [:],key) }
    private func noticeRevision(_ request: String) throws -> String {
        guard !request.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, request.utf16.count <= 128, !request.contains("\0") else { throw AccountLedgerError.invalid("请求标识无效。") }
        return "rev_notice_" + SHA256.hash(data: Data(request.utf8)).map { String(format: "%02x",$0) }.joined().prefix(24)
    }
    private func noticeRoot(_ book: String,_ id: String) throws -> NoticeRecord {
        guard let value = try store.get(collection: "finance_plans",id: id), noticeText(value,"bookId") == book, AccountLedgerScheduleNotice.isNotice(collection: "finance_plans",value: value) else { throw AccountLedgerError.invalid("找不到当前账本的投递记录。") }
        try AccountLedgerContract.validate(collection: "finance_plans",value: value); return value
    }
    private func noticeTime() -> String {
        let formatter = DateFormatter(); formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.calendar = Calendar(identifier: .gregorian); formatter.timeZone = TimeZone(secondsFromGMT: 0); formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss.SSS'Z'"; return formatter.string(from: Date())
    }
    public func scheduleNotices(bookID: String,scheduleID: String = "",offset: Int = 0,limit: Int = 100) throws -> [String: ConnorJSONValue] { try store.inContext { try store.transaction {
        guard (0...100000).contains(offset),(1...200).contains(limit) else { throw AccountLedgerError.invalid("投递记录分页无效。") }; _ = try scheduleBook(bookID)
        let conflicts = try store.conflicts(bookID: bookID)
        let all = try store.list(collection: "finance_plans",bookID: bookID).filter { AccountLedgerScheduleNotice.isNotice(collection: "finance_plans",value: $0) && (scheduleID.isEmpty || noticeText($0,"scheduleId") == scheduleID) }.sorted { a,b in let x = noticeText(a,"dueDate"), y = noticeText(b,"dueDate"); return x == y ? noticeText(a,"id") < noticeText(b,"id") : x > y }
        let rows = all.dropFirst(offset).prefix(limit).map { value -> ConnorJSONValue in
            var row = value; row["hasVersionConflict"] = .bool(conflicts.contains { noticeText($0,"collection") == "finance_plans" && noticeText($0,"id") == noticeText(value,"id") })
            let meaning: String
            switch noticeText(value,"state") { case "reserved": meaning = "等待普通同步确认"; case "attempted": meaning = "结果未知，可能已提交系统"; case "submitted": meaning = "已提交系统，送达未确认"; case "failed": meaning = "系统接口未接受，本次不自动重试"; default: meaning = "已取消，不自动恢复" }
            row["deliveryMeaning"] = .string(meaning); return .object(row)
        }
        return ["state": .string("schedule_notices"),"bookId": .string(bookID),"scheduleId": .string(scheduleID),"totalCount": .number(Double(all.count)),"offset": .number(Double(offset)),"limit": .number(Double(limit)),"hasMore": .bool(offset + limit < all.count),"rows": .array(rows),"postedTransactionCount": .number(0)]
    } } }
    public func cancelScheduleNotice(bookID: String,id: String,expectedRevisionID: String,requestID: String) throws -> [String: ConnorJSONValue] {
        let revision = try noticeRevision(requestID)
        return try store.inContext { try store.transaction {
            if let prior = try store.noticeReceipt(requestID: requestID) { guard noticeText(prior,"bookId") == bookID, noticeText(prior,"id") == id, noticeText(prior,"parentRevisionId") == expectedRevisionID, noticeText(prior,"state") == "cancelled", noticeText(prior,"revisionId") == revision else { throw AccountLedgerError.invalid("同一请求不能改变取消操作。") }; return prior }
            _ = try scheduleBook(bookID); let old = try noticeRoot(bookID,id); guard noticeText(old,"revisionId") == expectedRevisionID else { throw AccountLedgerError.invalid("投递状态已变化，请重新查看。") }
            let value = try AccountLedgerScheduleNotice.transition(old: old,state: "cancelled",request: requestID,recordedAt: noticeTime()); try store.save(collection: "finance_plans",value: value,requestID: requestID); return value
        } }
    }
    public func retryScheduleNotice(bookID: String,id: String,expectedRevisionID: String,expectedPlanRevisionID: String,expectedReminderRevisionID: String,expectedOccurrenceRevisionID: String,reason: String,requestID: String) throws -> [String: ConnorJSONValue] {
        let revision = try noticeRevision(requestID)
        return try store.inContext { try store.transaction {
            if let prior = try store.noticeReceipt(requestID: requestID) { guard noticeText(prior,"bookId") == bookID, noticeText(prior,"id") == id, noticeText(prior,"parentRevisionId") == expectedRevisionID, noticeText(prior,"state") == "reserved", (AccountLedgerImportDraft.integer(prior,"attemptNo") ?? 0) > 0, noticeText(prior,"revisionId") == revision, noticeText(prior,"retryReason").utf8.elementsEqual(reason.utf8), noticeText(prior,"planRevisionId") == expectedPlanRevisionID, noticeText(prior,"reminderRevisionId") == expectedReminderRevisionID, noticeText(prior,"occurrenceRevisionId") == expectedOccurrenceRevisionID else { throw AccountLedgerError.invalid("同一请求不能改变明确重试的内容。") }; return prior }
            let book = try scheduleBook(bookID,write: true); let old = try noticeRoot(bookID,id)
            guard noticeText(old,"revisionId") == expectedRevisionID, noticeText(old,"state") != "reserved" else { throw AccountLedgerError.invalid("投递状态已变化或仍在等待同步。") }
            let plan = try scheduleRoot(bookID,noticeText(old,"scheduleId")); let device = try noticeText(reminderDevice(),"deviceId")
            guard let route = try store.get(collection: "finance_plans",id: noticeText(old,"reminderId")), !device.isEmpty, noticeText(route,"deviceId") == device, noticeText(plan,"revisionId") == expectedPlanRevisionID, noticeText(route,"revisionId") == expectedReminderRevisionID else { throw AccountLedgerError.invalid("请选择本机当前归属的提醒并重新核对版本。") }
            let snapshot = try AccountLedgerOccurrenceProjection.Snapshot(book: book,plans: store.list(collection: "finance_plans",bookID: bookID),accounts: store.list(collection: "finance_accounts",bookID: bookID),transactions: store.list(collection: "finance_transactions",bookID: bookID),batches: store.list(collection: "finance_batches",bookID: bookID),sources: store.list(collection: "finance_sources",bookID: bookID),conflicts: store.conflicts(bookID: bookID))
            guard let zone = TimeZone(identifier: noticeText(book,"timeZone")) else { throw AccountLedgerError.invalid("账本时区无效。") }
            let formatter = DateFormatter(); formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.calendar = Calendar(identifier: .gregorian); formatter.timeZone = zone; formatter.dateFormat = "yyyy-MM-dd"
            let preview = try AccountLedgerReminderProjection.preview(snapshot,reminder: route,today: formatter.string(from: Date()),device: device,notificationAllowed: true,syncConfirmed: true,offset: 0,limit: 200)
            let day = noticeText(old,"dueDate"); guard case let .array(rows)? = preview["rows"], rows.contains(where: { row in guard case let .object(value) = row else { return false }; return noticeText(value,"dueDate") == day && value["eligible"] == .bool(true) }) else { throw AccountLedgerError.invalid("本期已核对、已跳过、超出窗口或存在争议，不能重试。") }
            let key = try AccountLedgerScheduleOccurrence.key(book: bookID,schedule: noticeText(plan,"id"),date: day); let occurrence = try store.get(collection: "finance_plans",id: "occurrence_" + key.prefix(24))
            guard noticeText(occurrence,"revisionId") == expectedOccurrenceRevisionID else { throw AccountLedgerError.invalid("本期核对已变化，请重新查看。") }
            let value = try AccountLedgerScheduleNotice.transition(old: old,state: "reserved",request: requestID,recordedAt: noticeTime(),retry: .init(reminder: route,plan: plan,occurrenceRevision: expectedOccurrenceRevisionID,reason: reason)); try store.save(collection: "finance_plans",value: value,requestID: requestID); return value
        } }
    }
}
