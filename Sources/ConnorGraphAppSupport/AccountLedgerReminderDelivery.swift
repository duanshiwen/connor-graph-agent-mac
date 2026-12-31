import Foundation
import CryptoKit
/// Constructed by the completed ordinary account-sync path, never by conversation arguments.
public final class AccountLedgerSyncConfirmation: Sendable {
    let owner: String; let context: String; let device: String
    private let issued = ProcessInfo.processInfo.systemUptime
    init(owner: String,context: String,device: String) { self.owner = owner; self.context = context; self.device = device }
    var fresh: Bool { let elapsed = ProcessInfo.processInfo.systemUptime - issued; return elapsed >= 0 && elapsed < 30 }
}
public final class AccountLedgerNotificationAttempt: @unchecked Sendable {
    let owner: String; let context: String; let revision: String
    public let noticeID: String; public let bookID: String; public let scheduleID: String; public let dueDate: String
    private let lock = NSLock(); private var claimed = false
    private let issued = ProcessInfo.processInfo.systemUptime
    var fresh: Bool { let elapsed = ProcessInfo.processInfo.systemUptime - issued; return elapsed >= 0 && elapsed < 30 }
    public var accountScope: String { owner }
    public var title: String { "康纳同学" }
    public var body: String { "有一项财务计划需要核对。打开财务查看详情。" }
    init(owner: String,context: String,value: [String: ConnorJSONValue]) { self.owner = owner; self.context = context; revision = AccountLedgerContract.text(value,"revisionId"); noticeID = AccountLedgerContract.text(value,"id"); bookID = AccountLedgerContract.text(value,"bookId"); scheduleID = AccountLedgerContract.text(value,"scheduleId"); dueDate = AccountLedgerContract.text(value,"dueDate") }
    func claim() -> Bool { lock.lock(); defer { lock.unlock() }; guard !claimed else { return false }; claimed = true; return true }
}
public struct AccountLedgerReminderWork: Sendable { public let state: String; public let receipt: [String: ConnorJSONValue]?; public let attempt: AccountLedgerNotificationAttempt?; init(_ state: String,receipt: [String: ConnorJSONValue]? = nil,attempt: AccountLedgerNotificationAttempt? = nil) { self.state = state; self.receipt = receipt; self.attempt = attempt } }
extension AccountLedgerService {
    private typealias DeliveryRecord = [String: ConnorJSONValue]
    private func deliveryText(_ v: DeliveryRecord?,_ k: String) -> String { AccountLedgerContract.text(v ?? [:],k) }
    private func deliveryHash(_ s: String) -> String { SHA256.hash(data: Data(s.utf8)).map { String(format: "%02x",$0) }.joined().prefix(24).description }
    private func deliveryRequest(_ state: String,_ v: DeliveryRecord) -> String { "notice_" + state + "_" + deliveryHash(deliveryText(v,"revisionId")) }
    private func deliveryTime(_ now: Date) -> String { let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.calendar = Calendar(identifier: .gregorian); f.timeZone = TimeZone(secondsFromGMT: 0); f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss.SSS'Z'"; return f.string(from: now) }
    private func deliverySnapshot(_ book: String) throws -> AccountLedgerOccurrenceProjection.Snapshot { guard let b = try store.get(collection: "finance_books",id: book) else { throw AccountLedgerError.invalid("找不到账本。") }; return try .init(book: b,plans: store.list(collection: "finance_plans",bookID: book),accounts: store.list(collection: "finance_accounts",bookID: book),transactions: store.list(collection: "finance_transactions",bookID: book),batches: store.list(collection: "finance_batches",bookID: book),sources: store.list(collection: "finance_sources",bookID: book),conflicts: store.conflicts(bookID: book)) }
    private func deliveryPreview(_ s: AccountLedgerOccurrenceProjection.Snapshot,_ route: DeliveryRecord,_ device: String,_ now: Date) throws -> DeliveryRecord {
        guard let zone = TimeZone(identifier: deliveryText(s.book,"timeZone")) else { throw AccountLedgerError.invalid("账本时区无效。") }; let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.calendar = Calendar(identifier: .gregorian); f.timeZone = zone; f.dateFormat = "yyyy-MM-dd"; return try AccountLedgerReminderProjection.preview(s,reminder: route,today: f.string(from: now),device: device,notificationAllowed: true,syncConfirmed: true,offset: 0,limit: 200)
    }
    private func deliveryRows(_ v: DeliveryRecord) -> [DeliveryRecord] { guard case let .array(rows)? = v["rows"] else { return [] }; return rows.compactMap { if case let .object(v) = $0 { return v }; return nil } }
    private func deliveryObject(_ v: DeliveryRecord,_ key: String) -> DeliveryRecord? { if case let .object(r)? = v[key] { return r }; return nil }
    private func deliveryEligible(_ v: DeliveryRecord,_ day: String) -> Bool { deliveryRows(v).contains { deliveryText($0,"dueDate") == day && $0["eligible"] == .bool(true) } }
    private func deliveryBasis(_ s: AccountLedgerOccurrenceProjection.Snapshot,_ n: DeliveryRecord,_ v: DeliveryRecord) throws -> Bool {
        guard let p = deliveryObject(v,"plan"), let r = deliveryObject(v,"reminder") else { return false }; let key = try AccountLedgerScheduleOccurrence.key(book: deliveryText(n,"bookId"),schedule: deliveryText(n,"scheduleId"),date: deliveryText(n,"dueDate")); let o = s.plans.first { deliveryText($0,"id") == "occurrence_" + key.prefix(24) }
        return deliveryText(p,"revisionId") == deliveryText(n,"planRevisionId") && deliveryText(r,"id") == deliveryText(n,"reminderId") && deliveryText(r,"revisionId") == deliveryText(n,"reminderRevisionId") && deliveryText(o,"revisionId") == deliveryText(n,"occurrenceRevisionId") && !s.conflicts.contains { deliveryText($0,"collection") == "finance_plans" && deliveryText($0,"id") == deliveryText(n,"id") }
    }
    public func processReminderSync(_ proof: AccountLedgerSyncConfirmation,notificationAllowed: Bool) throws -> AccountLedgerReminderWork { try reminderWorkAt(proof,notificationAllowed: notificationAllowed,now: Date()) }
    func reminderWorkAt(_ proof: AccountLedgerSyncConfirmation,notificationAllowed: Bool,now: Date) throws -> AccountLedgerReminderWork { try store.inContext(expected: proof.context) { try store.transaction {
        let device = try reminderDevice(); let pending = try store.hasPendingLedgerSync(); guard proof.fresh, proof.owner == store.scope, proof.context == store.contextStamp, proof.device == deliveryText(device,"deviceId"), !pending else { throw AccountLedgerError.invalid("提醒需要当前账号的最新普通同步确认。") }; guard notificationAllowed else { return .init("notification_permission_required") }
        for book in try store.list(collection: "finance_books") { let bookID = deliveryText(book,"id"); let s = try deliverySnapshot(bookID); var previews: [String: DeliveryRecord] = [:]
            for r in s.plans where AccountLedgerScheduleReminder.isReminder(collection: "finance_plans",value: r) && deliveryText(r,"deviceId") == proof.device { previews[deliveryText(r,"scheduleId")] = try deliveryPreview(s,r,proof.device,now) }
            for old in s.plans where AccountLedgerScheduleNotice.isNotice(collection: "finance_plans",value: old) && deliveryText(old,"state") == "reserved" && deliveryText(old,"deviceId") == proof.device {
                let id = deliveryText(old,"id"); if s.conflicts.contains(where: { deliveryText($0,"collection") == "finance_plans" && deliveryText($0,"id") == id }) { continue }; var eligible = false; if let v = previews[deliveryText(old,"scheduleId")] { let basis = try deliveryBasis(s,old,v); eligible = basis && deliveryEligible(v,deliveryText(old,"dueDate")) }
                let replayed = try store.history(collection: "finance_plans",id: id).contains { $0["attemptNo"] == old["attemptNo"] && ["attempted","submitted","failed"].contains(deliveryText($0,"state")) }; let state = eligible && !replayed ? "attempted" : "cancelled"; let request = deliveryRequest(state,old); let value = try AccountLedgerScheduleNotice.transition(old: old,state: state,request: request,recordedAt: deliveryTime(now)); try store.save(collection: "finance_plans",value: value,requestID: request); return .init(state,receipt: value,attempt: state == "attempted" ? .init(owner: proof.owner,context: proof.context,value: value) : nil)
            }
            for schedule in previews.keys.sorted() { guard let v = previews[schedule], let p = deliveryObject(v,"plan"), let r = deliveryObject(v,"reminder") else { continue }; for row in deliveryRows(v) where row["eligible"] == .bool(true) { let date = deliveryText(row,"dueDate"); let key = try AccountLedgerScheduleNotice.key(book: bookID,schedule: deliveryText(p,"id"),date: date); let id = "notice_" + key.prefix(24); if try store.noticeIdentityEverExisted(id: id) { continue }; let o = s.plans.first { deliveryText($0,"id") == deliveryText(row,"occurrenceId") }; let request = "notice_reserve_" + deliveryHash(key + "|" + proof.device + "|" + deliveryText(r,"revisionId")); let value = try AccountLedgerScheduleNotice.reserve(reminder: r,plan: p,date: date,occurrenceRevision: deliveryText(o,"revisionId"),request: request,recordedAt: deliveryTime(now)); try store.save(collection: "finance_plans",value: value,requestID: request); return .init("reserved",receipt: value) } }
        }; return .init("idle")
    } } }
    func validateReminderNotificationAttempt(_ ticket: AccountLedgerNotificationAttempt) throws { try store.inContext(expected: ticket.context) { try store.transaction {
            guard ticket.fresh, store.scope == ticket.owner, let current = try store.get(collection: "finance_plans",id: ticket.noticeID), deliveryText(current,"revisionId") == ticket.revision, deliveryText(current,"state") == "attempted" else { throw AccountLedgerError.invalid("投递上下文已变化。") }; let s = try deliverySnapshot(ticket.bookID); guard let r = s.plans.first(where: { deliveryText($0,"id") == deliveryText(current,"reminderId") }) else { throw AccountLedgerError.invalid("提醒依据已变化。") }; let device = try reminderDevice(); let v = try deliveryPreview(s,r,deliveryText(device,"deviceId"),Date()); let basis = try deliveryBasis(s,current,v); guard basis, deliveryEligible(v,ticket.dueDate) else { throw AccountLedgerError.invalid("本期不再具备提醒资格。") }
        } } }
    public func submitReminderNotification(_ ticket: AccountLedgerNotificationAttempt,submit: @Sendable (AccountLedgerNotificationAttempt) async throws -> Void) async throws -> Bool {
        guard ticket.claim() else { return false }; try validateReminderNotificationAttempt(ticket); try Task.checkCancellation(); var deliveryError = ""; do { try await submit(ticket) } catch is CancellationError { deliveryError = "系统通知提交已取消，结果可能未知。" } catch { deliveryError = "系统通知API未确认接收。" }
        return try store.inContext(expected: ticket.context) { try store.transaction { guard let old = try store.get(collection: "finance_plans",id: ticket.noticeID), deliveryText(old,"revisionId") == ticket.revision, deliveryText(old,"state") == "attempted" else { return false }; let state = deliveryError.isEmpty ? "submitted" : "failed"; let request = deliveryRequest(state,old); let value = try AccountLedgerScheduleNotice.transition(old: old,state: state,request: request,recordedAt: deliveryTime(Date()),error: deliveryError); try store.save(collection: "finance_plans",value: value,requestID: request); return true } }
    }
    public func retainedReminderNotificationIDs() throws -> Set<String> { try store.inContext { try store.transaction {
        var result = Set<String>(); let device = try reminderDevice(); let id = deliveryText(device,"deviceId"); guard !id.isEmpty else { return result }
        for book in try store.list(collection: "finance_books") { let bookID = deliveryText(book,"id"); let s = try deliverySnapshot(bookID); for r in s.plans where AccountLedgerScheduleReminder.isReminder(collection: "finance_plans",value: r) && deliveryText(r,"deviceId") == id { let v = try deliveryPreview(s,r,id,Date()); for n in s.plans where AccountLedgerScheduleNotice.isNotice(collection: "finance_plans",value: n) && deliveryText(n,"deviceId") == id && deliveryText(n,"scheduleId") == deliveryText(r,"scheduleId") && ["attempted","submitted"].contains(deliveryText(n,"state")) { let basis = try deliveryBasis(s,n,v); if basis && deliveryEligible(v,deliveryText(n,"dueDate")) { result.insert(deliveryText(n,"id")) } } } }; return result
    } } }
}
