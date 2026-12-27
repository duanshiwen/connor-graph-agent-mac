import Foundation

private final class AccountLedgerOwnerBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value = "local"
    func get() -> String { lock.lock(); defer { lock.unlock() }; return value }
    func set(_ next: String) -> Bool { lock.lock(); defer { lock.unlock() }; if value == next { return false }; value = next; return true }
}
private final class AccountLedgerRuntimeCache: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: AccountLedgerRuntime] = [:]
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
    private let owner = AccountLedgerOwnerBox()
    public let service: AccountLedgerService
    public var scope: String { owner.get() }
    public static func shared(paths: AppStoragePaths) throws -> AccountLedgerRuntime { try cache.get(paths: paths) }
    fileprivate init(paths: AppStoragePaths) throws {
        let owner = self.owner
        let store = try AccountLedgerStore(url: paths.graphDirectory.appendingPathComponent("account-ledger-v2.sqlite"), owner: { owner.get() })
        service = AccountLedgerService(store: store)
        store.onChanged = { [weak self] in
            NotificationCenter.default.post(name: Self.didChange, object: self)
            AppAccountSyncSignal.postLocalDataDidChange()
        }
    }
    public func setScope(_ value: String) {
        if owner.set(value) { NotificationCenter.default.post(name: Self.didChange, object: self) }
    }
}
