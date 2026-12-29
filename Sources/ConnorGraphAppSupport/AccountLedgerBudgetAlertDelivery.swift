import Foundation
import CryptoKit

public final class AccountLedgerBudgetNotificationAttempt: @unchecked Sendable {
    let owner: String,context: String,device: String,revision: String
    public let noticeID: String,bookID: String,budgetID: String,fromDate: String
    private let lock = NSLock(); private var claimed = false
    private let issued = ProcessInfo.processInfo.systemUptime
    var fresh: Bool { let elapsed = ProcessInfo.processInfo.systemUptime - issued; return elapsed >= 0 && elapsed < 30 }
    public var accountScope: String { owner }
    public var title: String { "康纳同学" }
    public var body: String { "有一项预算需要核对。打开财务查看详情。" }
    init(owner: String,context: String,device: String,value: [String: ConnorJSONValue]) { self.owner = owner; self.context = context; self.device = device; revision = AccountLedgerContract.text(value,"revisionId"); noticeID = AccountLedgerContract.text(value,"id"); bookID = AccountLedgerContract.text(value,"bookId"); budgetID = AccountLedgerContract.text(value,"budgetId"); fromDate = AccountLedgerContract.text(value,"fromDate") }
    func claim() -> Bool { lock.lock(); defer { lock.unlock() }; guard !claimed else { return false }; claimed = true; return true }
}
public struct AccountLedgerBudgetAlertWork: Sendable {
    public let state: String; public let receipt: [String: ConnorJSONValue]?; public let attempt: AccountLedgerBudgetNotificationAttempt?
    init(_ state: String,receipt: [String: ConnorJSONValue]? = nil,attempt: AccountLedgerBudgetNotificationAttempt? = nil) { self.state = state; self.receipt = receipt; self.attempt = attempt }
}
final class AccountLedgerBudgetAlertClaim: Sendable {
    let noticeID: String,revision: String,owner: String,context: String,device: String
    private let issued = ProcessInfo.processInfo.systemUptime
    var fresh: Bool { let elapsed = ProcessInfo.processInfo.systemUptime - issued; return elapsed >= 0 && elapsed < 30 }
    init(_ row: [String: ConnorJSONValue],owner: String,context: String,device: String) { noticeID = AccountLedgerContract.text(row,"id"); revision = AccountLedgerContract.text(row,"revisionId"); self.owner = owner; self.context = context; self.device = device }
}
extension AccountLedgerService {
    private typealias BudgetDeliveryRecord = [String: ConnorJSONValue]
    private func alertDeliveryText(_ v: BudgetDeliveryRecord?,_ k: String) -> String { AccountLedgerContract.text(v ?? [:],k) }
    private func alertDeliveryHash(_ s: String) -> String { String(SHA256.hash(data: Data(s.utf8)).map { String(format: "%02x",$0) }.joined().prefix(24)) }
    private func alertDeliveryRequest(_ phase: String,_ row: BudgetDeliveryRecord) -> String { "alert_" + phase + "_" + alertDeliveryHash(alertDeliveryText(row,"revisionId")) }
    private func alertDeliveryTime() -> String { let f = DateFormatter(); f.calendar = Calendar(identifier: .gregorian); f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = TimeZone(secondsFromGMT: 0); f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss.SSS'Z'"; return f.string(from: Date()) }
    private func alertAttemptNo(_ v: BudgetDeliveryRecord) -> Int { if case let .number(n)? = v["attemptNo"],let value = Int(exactly: n) { return value }; return -1 }
    private func alertDeliveryEligible(_ notice: BudgetDeliveryRecord,_ observation: BudgetDeliveryRecord,_ device: String) -> Bool {
        guard case let .object(config)? = observation["config"],case let .object(budget)? = observation["budget"],case let .array(levels)? = observation["reachedLevels"] else { return false }
        return observation["financiallyEligible"] == .bool(true) && levels.contains(notice["thresholdLevel"] ?? .null) && alertDeliveryText(config,"id") == alertDeliveryText(notice,"configId") && alertDeliveryText(config,"revisionId") == alertDeliveryText(notice,"configRevisionId") && alertDeliveryText(budget,"revisionId") == alertDeliveryText(notice,"budgetRevisionId") && alertDeliveryText(observation,"basis") == alertDeliveryText(notice,"basis") && alertDeliveryText(notice,"deviceId") == device
    }
    private func alertDeliveryDisputed(_ id: String) throws -> Bool { try store.conflicts().contains { alertDeliveryText($0,"collection") == "finance_plans" && alertDeliveryText($0,"id") == id } }
    public func processBudgetAlertSync(_ proof: AccountLedgerSyncConfirmation,notificationAllowed: Bool) throws -> AccountLedgerBudgetAlertWork { try store.inContext(expected: proof.context) { try store.transaction { () throws -> AccountLedgerBudgetAlertWork in
        let device = try reminderDevice(); let pending = try store.hasPendingLedgerSync(); guard proof.fresh,proof.owner == store.scope,proof.context == store.contextStamp,proof.device == alertDeliveryText(device,"deviceId"),!pending else { throw AccountLedgerError.invalid("预算提醒需要当前账号最新普通同步确认。") }; guard notificationAllowed else { return .init("notification_permission_required") }
        for claim in try store.takeBudgetAlertClaims(ownerID: proof.owner,context: proof.context,deviceID: proof.device) {
            guard let old = try store.get(collection: "finance_plans",id: claim.noticeID),alertDeliveryText(old,"revisionId") == claim.revision,alertDeliveryText(old,"state") == "reserved",try !alertDeliveryDisputed(claim.noticeID) else { continue }
            let view = try budgetAlertObservation(bookID: alertDeliveryText(old,"bookId"),budgetID: alertDeliveryText(old,"budgetId")); let history = try store.history(collection: "finance_plans",id: claim.noticeID); let replayed = history.contains { alertAttemptNo($0) >= alertAttemptNo(old) && ["attempted","submitted","failed","cancelled"].contains(alertDeliveryText($0,"state")) }; let eligible = alertDeliveryEligible(old,view,proof.device) && !replayed; let state = eligible ? "attempted" : "cancelled",request = alertDeliveryRequest(eligible ? "attempted" : "cancelled",old); let value = try AccountLedgerBudgetAlertNotice.transition(old: old,state: state,request: request,recordedAt: alertDeliveryTime()); let created = try store.commitBudgetAlertNotice(value: value,requestID: request)
            return .init(state,receipt: value,attempt: eligible && created ? AccountLedgerBudgetNotificationAttempt(owner: proof.owner,context: proof.context,device: proof.device,value: value) : nil)
        }
        for book in try store.list(collection: "finance_books") where book["archived"] != .bool(true) {
            let bookID = alertDeliveryText(book,"id"); for config in try store.list(collection: "finance_plans",bookID: bookID) where AccountLedgerBudgetAlert.isAlert(collection: "finance_plans",value: config) && config["enabled"] == .bool(true) && alertDeliveryText(config,"deviceId") == proof.device {
                let view = try budgetAlertObservation(bookID: bookID,budgetID: alertDeliveryText(config,"budgetId")); guard case let .number(n)? = view["candidateLevel"],let level = Int(exactly: n),case let .object(current)? = view["config"],case let .object(plan)? = view["budget"] else { continue }
                let key = try AccountLedgerBudgetAlertNotice.key(book: bookID,budget: alertDeliveryText(plan,"id"),from: alertDeliveryText(plan,"fromDate"),toExclusive: alertDeliveryText(plan,"toExclusive"),level: level); let request = "alert_reserve_" + alertDeliveryHash(key + "|" + proof.device + "|" + alertDeliveryText(current,"revisionId")); let value = try AccountLedgerBudgetAlertNotice.reserve(config: current,budget: plan,level: level,basis: alertDeliveryText(view,"basis"),request: request,recordedAt: alertDeliveryTime()); let created = try store.commitBudgetAlertNotice(value: value,requestID: request); if created { try store.registerBudgetAlertClaim(value,ownerID: proof.owner,context: proof.context,deviceID: proof.device) }; return .init("reserved",receipt: value)
            }
        }; return .init("idle")
    } } }
    public func submitBudgetNotification(_ ticket: AccountLedgerBudgetNotificationAttempt,submit: @Sendable (AccountLedgerBudgetNotificationAttempt) async throws -> Void) async throws -> Bool {
        guard ticket.claim() else { return false }
        try validateBudgetNotificationAttempt(ticket)
        try Task.checkCancellation(); let deliveryError: String; do { try await submit(ticket); deliveryError = "" } catch { deliveryError = "系统通知API未确认接收。" }
        return try store.inContext(expected: ticket.context) { try store.transaction {
            guard let old = try store.get(collection: "finance_plans",id: ticket.noticeID),alertDeliveryText(old,"revisionId") == ticket.revision,alertDeliveryText(old,"state") == "attempted" else { return false }; let state = deliveryError.isEmpty ? "submitted" : "failed",request = alertDeliveryRequest(deliveryError.isEmpty ? "submitted" : "failed",old); let value = try AccountLedgerBudgetAlertNotice.transition(old: old,state: state,request: request,recordedAt: alertDeliveryTime(),error: deliveryError); _ = try store.commitBudgetAlertNotice(value: value,requestID: request); return true
        } }
    }

    public func validateBudgetNotificationAttempt(_ ticket: AccountLedgerBudgetNotificationAttempt) throws {
        try store.inContext(expected: ticket.context) { try store.transaction {
            guard ticket.fresh,store.scope == ticket.owner,let old = try store.get(collection: "finance_plans",id: ticket.noticeID),alertDeliveryText(old,"revisionId") == ticket.revision,alertDeliveryText(old,"state") == "attempted",try !alertDeliveryDisputed(ticket.noticeID) else { throw AccountLedgerError.invalid("预算提醒投递上下文已变化。") }
            let device = try reminderDevice(); let view = try budgetAlertObservation(bookID: ticket.bookID,budgetID: ticket.budgetID); guard alertDeliveryEligible(old,view,alertDeliveryText(device,"deviceId")) else { throw AccountLedgerError.invalid("当前预算费用、额度或归属已变化。") }; let history = try store.history(collection: "finance_plans",id: ticket.noticeID); guard !history.contains(where: { alertAttemptNo($0) >= alertAttemptNo(old) && ["submitted","failed","cancelled"].contains(alertDeliveryText($0,"state")) }) else { throw AccountLedgerError.invalid("本次预算提醒已有后续历史，不能重放。") }
        } }
    }
    public func retainedBudgetNotificationIDs() throws -> Set<String> { try store.inContext { try store.transaction {
        var ids = Set<String>(); let device = try reminderDevice(),id = alertDeliveryText(device,"deviceId"); guard !id.isEmpty else { return ids }
        for book in try store.list(collection: "finance_books") { let bookID = alertDeliveryText(book,"id"); for notice in try store.list(collection: "finance_plans",bookID: bookID) where AccountLedgerBudgetAlertNotice.isNotice(collection: "finance_plans",value: notice) && alertDeliveryText(notice,"deviceId") == id && ["attempted","submitted"].contains(alertDeliveryText(notice,"state")) { let view = try budgetAlertObservation(bookID: bookID,budgetID: alertDeliveryText(notice,"budgetId")); if try !alertDeliveryDisputed(alertDeliveryText(notice,"id")),alertDeliveryEligible(notice,view,id) { ids.insert(alertDeliveryText(notice,"id")) } } }; return ids
    } } }
}
