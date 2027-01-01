import Foundation
import CryptoKit
@preconcurrency import UserNotifications

private final class LedgerNotificationObservers: @unchecked Sendable {
    private let lock = NSLock(); private var tokens: [NSObjectProtocol] = []
    func add(_ token: NSObjectProtocol) { lock.lock(); tokens.append(token); lock.unlock() }
    deinit { for token in tokens { NotificationCenter.default.removeObserver(token) } }
}
private struct LedgerNotificationItem: Sendable { let id: String; let account: String; let notice: String }
private final class LedgerNotificationLifetime: @unchecked Sendable { private let lock = NSLock(); private var active = true; func stop() { lock.lock(); active = false; lock.unlock() }; func get() -> Bool { lock.lock(); defer { lock.unlock() }; return active } }
/// Serializes finance-only notification submission and cancellation. Background work never requests permission.
public actor AccountLedgerNotificationCoordinator {
    private static let prefix = "connor_finance_"
    private let runtime: AccountLedgerRuntime
    private let identity: AppUserIdentityStore
    private let observers = LedgerNotificationObservers()
    private let lifetime = LedgerNotificationLifetime()
    private var running = false; private var needsCleanup = true
    private var pendingProof: AccountLedgerSyncConfirmation?
    public init(runtime: AccountLedgerRuntime,identity: AppUserIdentityStore) {
        self.runtime = runtime; self.identity = identity
        observers.add(NotificationCenter.default.addObserver(forName: AccountLedgerRuntime.didConfirmReminderSync,object: nil,queue: nil) { [weak self] note in guard let proof = note.object as? AccountLedgerSyncConfirmation else { return }; Task { await self?.confirmed(proof) } })
        observers.add(NotificationCenter.default.addObserver(forName: AccountLedgerRuntime.didChange,object: nil,queue: nil) { [weak self] _ in Task { await self?.refresh() } })
        Task { [weak self] in await self?.refresh() }
    }
    public func refresh() async { needsCleanup = true; await drain() }
    public nonisolated func stop() { lifetime.stop() }
    private func confirmed(_ proof: AccountLedgerSyncConfirmation) async {
        guard proof.owner == runtime.scope, proof.context == runtime.contextStamp, lifetime.get() else { return }
        Task { [runtime,identity] in
            try? await LedgerInbox.publish(runtime: runtime,identity: identity,owner: proof.context)
        }
        pendingProof = proof
        await drain()
    }
    private func drain() async {
        guard !running else { return }; running = true; defer { running = false }
        while lifetime.get() && (needsCleanup || pendingProof != nil) {
            needsCleanup = false; let proof = pendingProof; pendingProof = nil
            do {
                try await cleanup(); guard lifetime.get(), let proof, await Self.notificationAllowed(), await identity.isDeviceSyncEnabled else { continue }
                let service = runtime.service; let work = try await Task.detached(priority: .utility) { try service.processReminderSync(proof,notificationAllowed: true) }.value
                if let ticket = work.attempt { let runtime = self.runtime; let identity = self.identity; let lifetime = self.lifetime
                    _ = try await service.submitReminderNotification(ticket) { attempt in
                        guard await Self.notificationAllowed(), await identity.isDeviceSyncEnabled, lifetime.get(), attempt.fresh, runtime.scope == attempt.accountScope, runtime.contextStamp == attempt.context else { throw AccountLedgerError.invalid("系统通知权限或账号已变化。") }
                        try runtime.service.validateReminderNotificationAttempt(attempt)
                        let link = AccountLedgerNotificationLink(accountScope: attempt.accountScope,bookID: attempt.bookID,scheduleID: attempt.scheduleID,dueDate: attempt.dueDate,noticeID: attempt.noticeID); guard let url = link.url else { throw AccountLedgerError.invalid("通知入口无效。") }
                        let content = UNMutableNotificationContent(); content.title = "康纳同学"; content.body = "有一条待核对事项，请打开应用查看。"; content.sound = .default; content.userInfo = ["ledgerURL": url.absoluteString]; content.threadIdentifier = Self.prefix + attempt.accountScope
                        let id = Self.prefix + SHA256.hash(data: Data((attempt.accountScope + "|" + attempt.noticeID).utf8)).map { String(format: "%02x",$0) }.joined().prefix(48)
                        let request = UNNotificationRequest(identifier: id,content: content,trigger: nil)
                        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void,any Error>) in
                            guard lifetime.get(), runtime.contextStamp == attempt.context else { continuation.resume(throwing: AccountLedgerError.invalid("通知账号已变化。")); return }
                            UNUserNotificationCenter.current().add(request) { error in if let error { continuation.resume(throwing: error) } else { continuation.resume() } }
                        }
                    }
                }
                if work.state == "idle" {
                    let budgetWork = try await Task.detached(priority: .utility) { try service.processBudgetAlertSync(proof,notificationAllowed: true) }.value
                if let ticket = budgetWork.attempt { let runtime = self.runtime; let identity = self.identity; let lifetime = self.lifetime
                    _ = try await service.submitBudgetNotification(ticket) { attempt in
                        guard await Self.notificationAllowed(), await identity.isDeviceSyncEnabled, lifetime.get(), attempt.fresh, runtime.scope == attempt.accountScope, runtime.contextStamp == attempt.context else { throw AccountLedgerError.invalid("系统通知权限或账号已变化。") }
                        try runtime.service.validateBudgetNotificationAttempt(attempt)
                        let link = AccountLedgerNotificationLink(accountScope: attempt.accountScope,bookID: attempt.bookID,scheduleID: "",dueDate: attempt.fromDate,noticeID: attempt.noticeID,budgetID: attempt.budgetID); guard let url = link.url else { throw AccountLedgerError.invalid("通知入口无效。") }
                        let content = UNMutableNotificationContent(); content.title = "康纳同学"; content.body = "有一条待核对事项，请打开应用查看。"; content.sound = .default; content.userInfo = ["ledgerURL": url.absoluteString]; content.threadIdentifier = Self.prefix + attempt.accountScope
                        let id = Self.prefix + SHA256.hash(data: Data((attempt.accountScope + "|" + attempt.noticeID).utf8)).map { String(format: "%02x",$0) }.joined().prefix(48)
                        let request = UNNotificationRequest(identifier: id,content: content,trigger: nil)
                        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void,any Error>) in
                            guard lifetime.get(), runtime.contextStamp == attempt.context else { continuation.resume(throwing: AccountLedgerError.invalid("通知账号已变化。")); return }
                            UNUserNotificationCenter.current().add(request) { error in if let error { continuation.resume(throwing: error) } else { continuation.resume() } }
                        }
                    }
                }
                }
            } catch { /* Conservatively retain attempted/unknown; no automatic repeat of OS calls. */ }
        }
    }
    public static func notificationAllowed() async -> Bool { await withCheckedContinuation { continuation in UNUserNotificationCenter.current().getNotificationSettings { settings in continuation.resume(returning: settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional) } } }
    public static func requestPermission() async throws -> Bool { try await withCheckedThrowingContinuation { continuation in UNUserNotificationCenter.current().requestAuthorization(options: [.alert,.sound]) { allowed,error in if let error { continuation.resume(throwing: error) } else { continuation.resume(returning: allowed) } } } }
    private static func item(id: String,userInfo: [AnyHashable: Any]) -> LedgerNotificationItem? { guard id.hasPrefix(prefix) else { return nil }; guard let raw = userInfo["ledgerURL"] as? String, let url = URL(string: raw), let link = AccountLedgerNotificationLink.parse(url) else { return .init(id: id,account: "",notice: "") }; return .init(id: id,account: link.accountScope,notice: link.noticeID) }
    private func cleanup() async throws {
        let context = runtime.contextStamp; let account = runtime.scope; let enabled = await identity.isDeviceSyncEnabled; let allowed = await Self.notificationAllowed(); let service = runtime.service
        let retained: Set<String>; if enabled && allowed { retained = try await Task.detached(priority: .utility) { let schedule = try service.retainedReminderNotificationIDs(); let budget = try service.retainedBudgetNotificationIDs(); return schedule.union(budget) }.value } else { retained = [] }
        let delivered: [LedgerNotificationItem] = await withCheckedContinuation { continuation in UNUserNotificationCenter.current().getDeliveredNotifications { values in continuation.resume(returning: values.compactMap { Self.item(id: $0.request.identifier,userInfo: $0.request.content.userInfo) }) } }
        let pending: [LedgerNotificationItem] = await withCheckedContinuation { continuation in UNUserNotificationCenter.current().getPendingNotificationRequests { values in continuation.resume(returning: values.compactMap { Self.item(id: $0.identifier,userInfo: $0.content.userInfo) }) } }
        guard lifetime.get() else { return }; guard runtime.contextStamp == context else { needsCleanup = true; return }
        let removeDelivered = delivered.filter { $0.account != account || !retained.contains($0.notice) }.map(\.id); let removePending = pending.filter { $0.account != account || !retained.contains($0.notice) }.map(\.id)
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: removeDelivered); UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: removePending)
    }
}
