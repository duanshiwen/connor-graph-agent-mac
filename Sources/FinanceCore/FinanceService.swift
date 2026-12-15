#if canImport(CryptoKit) && canImport(Security)
import Foundation
import CryptoKit
import Security
import LocalAuthentication
import Darwin

// Only a native, already authenticated workspace may hold this actor. Never hand it to Base or an Agent.
actor FinanceService {
    struct Preview: Identifiable, Sendable {
        let id: String
        let digest: Data
        let command: Mutation
        let before, after: Statement
        let expires: ContinuousClock.Instant
    }

    private let file: URL
    private let binding: Data
    private let lockFD: Int32
    private var key: SymmetricKey?
    private var state: Journal?
    private var pending: Preview?
    private var receipts = [String: (Data, String)]()

    init(owner: String, create: Journal? = nil) throws {
        guard !owner.isEmpty else { throw FinanceError.denied }
        let binding = Data(SHA256.hash(data: Data(("finance_v1/local/" + owner).utf8)))
        let name = binding.map { String(format: "%02x", $0) }.joined()
        let fm = FileManager.default
        let support = try fm.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                 appropriateFor: nil, create: true)
        var folder = support.appendingPathComponent("ConnorFinance", isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var flags = URLResourceValues()
        flags.isExcludedFromBackup = true
        try folder.setResourceValues(flags)
        let file = folder.appendingPathComponent(name + ".sealed")
        let fd = Darwin.open(folder.appendingPathComponent(name + ".lck").path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw FinanceError.denied }
        var retainFD = false
        defer { if !retainFD { Darwin.close(fd) } }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw FinanceError.stale }
        let isNew = !fm.fileExists(atPath: file.path)
        guard isNew == (create != nil) else { throw FinanceError.stale }
        let key = try Self.authorizedKey(name, create: isNew)
        let state: Journal
        if let create {
            guard create.history.isEmpty, create.ledger.transactions.isEmpty else { throw FinanceError.invalid }
            _ = try create.summary()
            try Self.persist(create, key: key, binding: binding, file: file)
            state = create
        } else {
            let sealed = try AES.GCM.SealedBox(combined: Data(contentsOf: file))
            let bytes = try AES.GCM.open(sealed, using: key, authenticating: binding)
            struct Header: Decodable { let schemaVersion: String }
            guard try JSONDecoder().decode(Header.self, from: bytes).schemaVersion == "1" else {
                throw FinanceError.unsupported
            }
            state = try JSONDecoder().decode(Journal.self, from: bytes)
            _ = try state.summary()
        }
        self.binding = binding
        self.file = file
        self.key = key
        self.state = state
        self.lockFD = fd
        retainFD = true
    }

    deinit { Darwin.close(lockFD) }

    private static func authorizedKey(_ account: String, create: Bool) throws -> SymmetricKey {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecUseDataProtectionKeychain: true,
            kSecAttrService: "ConnorFinance.Local.v1", kSecAttrAccount: account
        ]
        if create {
            guard let access = SecAccessControlCreateWithFlags(nil,
                         kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly, .userPresence, nil) else {
                throw FinanceError.denied
            }
            var attributes = query
            attributes[kSecAttrAccessControl] = access
            attributes[kSecValueData] = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
            let status = SecItemAdd(attributes as CFDictionary, nil)
            // Interrupted first open can leave a protected key, but no committed encrypted file.
            guard status == errSecSuccess || status == errSecDuplicateItem else { throw FinanceError.denied }
        }
        var lookup = query
        let context = LAContext()
        defer { context.invalidate() }
        context.localizedReason = "解锁本机财务账本"
        lookup[kSecUseAuthenticationContext] = context
        lookup[kSecReturnData] = true
        var item: CFTypeRef?
        guard SecItemCopyMatching(lookup as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data, data.count == 32 else { throw FinanceError.locked }
        return SymmetricKey(data: data)
    }

    private static func persist(_ journal: Journal, key: SymmetricKey, binding: Data, file: URL) throws {
        let raw = try JSONEncoder().encode(journal)
        guard let sealed = try AES.GCM.seal(raw, using: key, authenticating: binding).combined else {
            throw FinanceError.corrupt
        }
        try sealed.write(to: file, options: .atomic)
    }

    func lock() {
        pending = nil
        receipts.removeAll()
        key = nil
        state = nil
    }

    func snapshot() throws -> Journal {
        guard let state else { throw FinanceError.locked }
        return state
    }

    func report() throws -> Statement { try snapshot().summary() }

    func cancel() { pending = nil }

    func prepare(_ mutation: Mutation) throws -> Preview {
        pending = nil
        var projected = try snapshot()
        let before = try projected.summary()
        _ = try projected.apply(mutation, sync: false)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let digest = Data(SHA256.hash(data: try encoder.encode(mutation)))
        let preview = try Preview(id: financeID(), digest: digest, command: mutation, before: before,
                                  after: projected.summary(), expires: .now.advanced(by: .seconds(300)))
        pending = preview
        return preview
    }

    // Confirmation belongs to this unlocked actor instance. No model-facing API accepts approval material.
    func confirmFromNativeView(id: String, digest: Data) throws -> String {
        guard let key, var next = state else { throw FinanceError.locked }
        if let receipt = receipts[id], receipt.0 == digest { return receipt.1 }
        guard let preview = pending, preview.id == id, preview.digest == digest,
              preview.expires > ContinuousClock.now else { throw FinanceError.stale }
        let op = try next.apply(preview.command, sync: false)
        try Self.persist(next, key: key, binding: binding, file: file)
        state = next
        pending = nil
        receipts[id] = (digest, op)
        return op
    }
}
#endif
