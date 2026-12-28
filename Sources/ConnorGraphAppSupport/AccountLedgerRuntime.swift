import Foundation

private final class AccountLedgerOwnerBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value = "local"
    func get() -> String { lock.lock(); defer { lock.unlock() }; return value }
    private let contextNonce = UUID().uuidString
    private var session = ""
    private var generation: UInt64 = 0
    private var available = true
    func stamp() -> String { lock.lock(); defer { lock.unlock() }; return available ? value + "|" + contextNonce + "|" + String(generation) : "" }
    func set(_ next: String, session: String, available: Bool) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard value != next || self.session != session || self.available != available else { return false }
        value = next; self.session = session; self.available = available; generation &+= 1; return true
    }
}
private final class AccountLedgerReminderDeviceBox: @unchecked Sendable { private let lock = NSLock(); private var value = ""; func get() -> String { lock.lock(); defer { lock.unlock() }; return value }; func set(_ id: String) { lock.lock(); defer { lock.unlock() }; value = id } }
private final class AccountLedgerRuntimeCache: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: AccountLedgerRuntime] = [:]
    func existing(directory: URL) -> AccountLedgerRuntime? { lock.lock(); defer { lock.unlock() }; return values[directory.standardizedFileURL.path] }
    func get(paths: AppStoragePaths) throws -> AccountLedgerRuntime {
        lock.lock(); defer { lock.unlock() }
        let key = paths.applicationSupportDirectory.standardizedFileURL.path
        if let value = values[key] { return value }
        let value = try AccountLedgerRuntime(paths: paths); values[key] = value; return value
    }
}
/// The UI, ordinary chat tools and sync adapter share this account-scoped runtime.
public final class AccountLedgerRuntime: @unchecked Sendable {
    private static let cache = AccountLedgerRuntimeCache()
    public static let didChange = Notification.Name("ConnorAccountLedgerV2Changed")
    public static let didConfirmReminderSync = Notification.Name("ConnorAccountLedgerV2SyncConfirmed")
    static func existing(applicationSupportDirectory: URL) -> AccountLedgerRuntime? { cache.existing(directory: applicationSupportDirectory) }
    func confirmReminderSync(account: String,device: String,expectedContext: String) throws {
        try service.store.inContext(expected: expectedContext) { guard scope == account, !expectedContext.isEmpty, try !service.store.hasPendingLedgerSync() else { return }; let proof = AccountLedgerSyncConfirmation(owner: account,context: expectedContext,device: device); NotificationCenter.default.post(name: Self.didConfirmReminderSync,object: proof) }
    }
    private let owner = AccountLedgerOwnerBox()
    private let reminderDevice = AccountLedgerReminderDeviceBox()
    public func setReminderDeviceID(_ id: String) { reminderDevice.set(id) }
    public let service: AccountLedgerService
    public var scope: String { owner.get() }
    public var contextStamp: String { owner.stamp() }
    public static func shared(paths: AppStoragePaths) throws -> AccountLedgerRuntime { try cache.get(paths: paths) }
    fileprivate init(paths: AppStoragePaths) throws {
        let owner = self.owner
        let store = try AccountLedgerStore(url: paths.graphDirectory.appendingPathComponent("account-ledger-v2.sqlite"), owner: { owner.get() }, context: { owner.stamp() })
        let reminderDevice = self.reminderDevice
        service = AccountLedgerService(store: store,reminderDeviceID: { reminderDevice.get() })
        store.onChanged = { [weak self] in
            NotificationCenter.default.post(name: Self.didChange, object: self)
            AppAccountSyncSignal.postLocalDataDidChange()
        }
    }
    public func setScope(_ value: String, sessionStamp: String = "", available: Bool = true) {
        if owner.set(value, session: sessionStamp, available: available) { NotificationCenter.default.post(name: Self.didChange, object: self) }
    }
}
